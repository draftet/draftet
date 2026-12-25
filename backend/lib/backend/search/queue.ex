defmodule Backend.Search.Queue do
  @moduledoc """
  Asynchronous, deduplicating, per-workspace search indexing queue.

  Keeps write paths (`Operations`, `Messages`, `Permissions`, `Tables`, `Blocks`) fast and
  resilient when an external search backend is slow or temporarily unreachable, while
  serializing indexing per workspace so concurrent transactions cannot overwrite newer
  documents with stale snapshots.

  In test mode (`config :backend, Backend.Search, async_indexing: false`), `enqueue/2` runs
  synchronously in the caller's process so Ecto Sandbox transactions stay visible.
  """

  use GenServer

  require Logger

  alias Backend.Search
  alias Backend.Search.Indexer

  @default_debounce_ms 100

  defstruct pending: %{}, timers: %{}, running: %{}, waiters: %{}

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Enqueues a dirty search event for `workspace_id`."
  def enqueue(workspace_id, event) when is_binary(workspace_id) do
    if async_enabled?() and Process.whereis(__MODULE__) != nil do
      GenServer.cast(__MODULE__, {:enqueue, workspace_id, event})
    else
      safe_process(workspace_id, merge_event(new_batch(), event))
    end
  end

  @doc """
  Blocks until all currently enqueued work for `workspace_id` has completed.
  Primarily used in tests and maintenance tasks.
  """
  def flush(workspace_id, timeout \\ 15_000) when is_binary(workspace_id) do
    if async_enabled?() and Process.whereis(__MODULE__) != nil do
      GenServer.call(__MODULE__, {:flush, workspace_id}, timeout)
    else
      :ok
    end
  end

  defp async_enabled? do
    Application.get_env(:backend, Search, [])
    |> Keyword.get(:async_indexing, true)
  end

  defp debounce_ms do
    Application.get_env(:backend, Search, [])
    |> Keyword.get(:debounce_ms, @default_debounce_ms)
  end

  # ---------------------------------------------------------------------------
  # GenServer Callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(_opts) do
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_cast({:enqueue, workspace_id, event}, state) do
    batch =
      state.pending
      |> Map.get(workspace_id, new_batch())
      |> merge_event(event)

    state = %{state | pending: Map.put(state.pending, workspace_id, batch)}
    {:noreply, schedule_workspace(state, workspace_id)}
  end

  @impl true
  def handle_call({:flush, workspace_id}, from, state) do
    has_pending? = Map.has_key?(state.pending, workspace_id)
    is_running? = Map.has_key?(state.running, workspace_id)

    cond do
      not has_pending? and not is_running? ->
        {:reply, :ok, state}

      true ->
        state = cancel_timer(state, workspace_id)
        waiters = Map.update(state.waiters, workspace_id, [from], &[from | &1])
        state = %{state | waiters: waiters}
        state = maybe_start_worker(state, workspace_id)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:flush_workspace, workspace_id}, state) do
    state = %{state | timers: Map.delete(state.timers, workspace_id)}
    {:noreply, maybe_start_worker(state, workspace_id)}
  end

  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_worker(state, ref)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    if reason not in [:normal, :shutdown] do
      Logger.warning("Search indexing task crashed: #{inspect(reason)}")
    end

    {:noreply, finish_worker(state, ref)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ---------------------------------------------------------------------------
  # Queue Scheduling
  # ---------------------------------------------------------------------------

  defp schedule_workspace(state, workspace_id) do
    cond do
      Map.has_key?(state.running, workspace_id) ->
        state

      Map.has_key?(state.timers, workspace_id) ->
        state

      true ->
        delay = debounce_ms()

        if delay <= 0 do
          maybe_start_worker(state, workspace_id)
        else
          ref = Process.send_after(self(), {:flush_workspace, workspace_id}, delay)
          %{state | timers: Map.put(state.timers, workspace_id, ref)}
        end
    end
  end

  defp cancel_timer(state, workspace_id) do
    case Map.pop(state.timers, workspace_id) do
      {nil, _timers} ->
        state

      {ref, timers} ->
        Process.cancel_timer(ref)
        %{state | timers: timers}
    end
  end

  defp maybe_start_worker(state, workspace_id) do
    if Map.has_key?(state.running, workspace_id) do
      state
    else
      case Map.pop(state.pending, workspace_id) do
        {nil, _pending} ->
          reply_waiters(state, workspace_id)

        {batch, pending} ->
          task =
            Task.Supervisor.async_nolink(Backend.Search.TaskSupervisor, fn ->
              safe_process(workspace_id, batch)
            end)

          %{
            state
            | pending: pending,
              running: Map.put(state.running, workspace_id, task.ref)
          }
      end
    end
  end

  defp finish_worker(state, ref) do
    case Enum.find(state.running, fn {_ws, r} -> r == ref end) do
      nil ->
        state

      {workspace_id, _ref} ->
        state = %{state | running: Map.delete(state.running, workspace_id)}

        if Map.has_key?(state.pending, workspace_id) do
          if Map.has_key?(state.waiters, workspace_id) do
            maybe_start_worker(state, workspace_id)
          else
            schedule_workspace(state, workspace_id)
          end
        else
          reply_waiters(state, workspace_id)
        end
    end
  end

  defp reply_waiters(state, workspace_id) do
    case Map.pop(state.waiters, workspace_id) do
      {nil, _waiters} ->
        state

      {froms, waiters} ->
        Enum.each(froms, &GenServer.reply(&1, :ok))
        %{state | waiters: waiters}
    end
  end

  # ---------------------------------------------------------------------------
  # Batch Merging & Execution
  # ---------------------------------------------------------------------------

  defp new_batch do
    %{
      delete_workspace: false,
      blocks: MapSet.new(),
      subtrees: MapSet.new(),
      rows: MapSet.new(),
      table_rows: MapSet.new(),
      channel_messages: MapSet.new(),
      messages_upsert: MapSet.new(),
      messages_delete: MapSet.new()
    }
  end

  defp merge_event(_batch, :delete_workspace) do
    %{new_batch() | delete_workspace: true}
  end

  defp merge_event(%{delete_workspace: true} = batch, _event), do: batch

  defp merge_event(batch, {:blocks, ids}),
    do: %{batch | blocks: MapSet.union(batch.blocks, MapSet.new(ids))}

  defp merge_event(batch, {:subtrees, ids}),
    do: %{batch | subtrees: MapSet.union(batch.subtrees, MapSet.new(ids))}

  defp merge_event(batch, {:rows, ids}),
    do: %{batch | rows: MapSet.union(batch.rows, MapSet.new(ids))}

  defp merge_event(batch, {:table_rows, ids}),
    do: %{batch | table_rows: MapSet.union(batch.table_rows, MapSet.new(ids))}

  defp merge_event(batch, {:channel_messages, ids}),
    do: %{batch | channel_messages: MapSet.union(batch.channel_messages, MapSet.new(ids))}

  defp merge_event(batch, {:message_upsert, id}) do
    %{
      batch
      | messages_upsert: MapSet.put(batch.messages_upsert, id),
        messages_delete: MapSet.delete(batch.messages_delete, id)
    }
  end

  defp merge_event(batch, {:message_delete, id}) do
    %{
      batch
      | messages_delete: MapSet.put(batch.messages_delete, id),
        messages_upsert: MapSet.delete(batch.messages_upsert, id)
    }
  end

  defp safe_process(workspace_id, batch) do
    process_batch(workspace_id, batch)
    indexed("ok")
  rescue
    error ->
      indexed("failed")

      Logger.warning(
        "Search indexing failed for workspace #{workspace_id}: #{Exception.message(error)}"
      )

      :ok
  catch
    kind, reason ->
      indexed("failed")
      Logger.warning("Search indexing #{kind} for workspace #{workspace_id}: #{inspect(reason)}")
      :ok
  end

  defp indexed(result),
    do: :telemetry.execute([:backend, :search, :indexing], %{count: 1}, %{result: result})

  defp process_batch(workspace_id, %{delete_workspace: true}) do
    Search.backend().delete_workspace(workspace_id)
    :ok
  end

  defp process_batch(workspace_id, batch) do
    backend = Search.backend()

    subtree_ids = MapSet.to_list(batch.subtrees)

    Enum.each(subtree_ids, fn root_id ->
      Indexer.sync_subtree(workspace_id, root_id, backend)
    end)

    block_ids =
      batch.blocks
      |> MapSet.difference(batch.subtrees)
      |> MapSet.to_list()

    if block_ids != [] do
      Indexer.sync_blocks(workspace_id, block_ids, backend)
    end

    table_row_ids = MapSet.to_list(batch.table_rows)

    if table_row_ids != [] do
      Indexer.sync_table_rows(workspace_id, table_row_ids, backend)
    end

    row_ids = MapSet.to_list(batch.rows)

    if row_ids != [] do
      Indexer.sync_rows(workspace_id, row_ids, backend)
    end

    channel_ids = MapSet.to_list(batch.channel_messages)

    if channel_ids != [] do
      Indexer.sync_channel_messages(workspace_id, channel_ids, backend)
    end

    delete_msg_ids = MapSet.to_list(batch.messages_delete)

    if delete_msg_ids != [] do
      Indexer.delete_messages(workspace_id, delete_msg_ids, backend)
    end

    upsert_msg_ids = MapSet.to_list(batch.messages_upsert)

    if upsert_msg_ids != [] do
      Indexer.sync_messages(workspace_id, upsert_msg_ids, backend)
    end

    :ok
  end
end
