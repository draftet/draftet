defmodule Backend.Usage.Tracker do
  @moduledoc """
  Lightweight in-memory ETS delta overlay for workspace and per-space storage usage.

  Writes increment/decrement ETS counters in O(1) without touching the database. Reads combine
  the last reconciled snapshot (`workspace_usage` / `workspace_space_usage`) with these deltas.
  Exact reconciliation (`Backend.Usage.reconcile_workspace!/1`) resets the deltas for a
  workspace after writing exact totals.
  """

  use GenServer
  require Logger

  import Ecto.Query

  alias Backend.Repo
  alias Backend.Usage.{WorkspaceSpaceUsage, WorkspaceUsage}

  @ets_table :backend_usage_deltas
  @flush_interval_ms 10_000

  @db_categories ~w(pages tables apps messages history agents)a

  def ets_table, do: @ets_table

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Records an approximate database byte delta (positive or negative) for a workspace/space."
  def record_db(workspace_id, space_id, category, delta_bytes)
      when is_binary(workspace_id) and category in @db_categories and is_integer(delta_bytes) and
             delta_bytes != 0 do
    ensure_table()
    :ets.update_counter(@ets_table, {:ws, workspace_id, category}, {2, delta_bytes}, {{:ws, workspace_id, category}, 0})

    if is_binary(space_id) do
      :ets.update_counter(
        @ets_table,
        {:space, workspace_id, space_id, :db},
        {2, delta_bytes},
        {{:space, workspace_id, space_id, :db}, 0}
      )
    end

    :ok
  end

  def record_db(_workspace_id, _space_id, _category, _delta_bytes), do: :ok

  @doc "Records an exact file byte delta (positive on upload, negative on delete)."
  def record_file(workspace_id, space_id, delta_bytes)
      when is_binary(workspace_id) and is_integer(delta_bytes) and delta_bytes != 0 do
    ensure_table()
    :ets.update_counter(@ets_table, {:ws, workspace_id, :files}, {2, delta_bytes}, {{:ws, workspace_id, :files}, 0})

    if is_binary(space_id) do
      :ets.update_counter(
        @ets_table,
        {:space, workspace_id, space_id, :file},
        {2, delta_bytes},
        {{:space, workspace_id, space_id, :file}, 0}
      )
    end

    :ok
  end

  def record_file(_workspace_id, _space_id, _delta_bytes), do: :ok

  @doc "Returns current unflushed ETS byte deltas for `workspace_id`."
  def workspace_deltas(workspace_id) when is_binary(workspace_id) do
    if :ets.whereis(@ets_table) == :undefined do
      zero_deltas()
    else
      pages = lookup({:ws, workspace_id, :pages})
      tables = lookup({:ws, workspace_id, :tables})
      apps = lookup({:ws, workspace_id, :apps})
      messages = lookup({:ws, workspace_id, :messages})
      history = lookup({:ws, workspace_id, :history})
      agents = lookup({:ws, workspace_id, :agents})
      files = lookup({:ws, workspace_id, :files})

      %{
        pages_bytes: pages,
        tables_bytes: tables,
        apps_bytes: apps,
        messages_bytes: messages,
        history_bytes: history,
        agents_bytes: agents,
        db_bytes: pages + tables + apps + messages + history + agents,
        file_bytes: files
      }
    end
  end

  @doc "Returns current unflushed ETS deltas per space for `workspace_id`."
  def space_deltas(workspace_id) when is_binary(workspace_id) do
    if :ets.whereis(@ets_table) == :undefined do
      %{}
    else
      @ets_table
      |> :ets.match_object({{:space, workspace_id, :_, :_}, :_})
      |> Enum.reduce(%{}, fn {{:space, ^workspace_id, space_id, kind}, delta}, acc ->
        entry = Map.get(acc, space_id, %{db_bytes: 0, file_bytes: 0})

        entry =
          case kind do
            :db -> %{entry | db_bytes: entry.db_bytes + delta}
            :file -> %{entry | file_bytes: entry.file_bytes + delta}
          end

        Map.put(acc, space_id, entry)
      end)
    end
  end

  @doc "Clears ETS deltas for `workspace_id` (called right after exact reconciliation)."
  def clear_workspace(workspace_id) when is_binary(workspace_id) do
    if :ets.whereis(@ets_table) != :undefined do
      :ets.select_delete(@ets_table, [
        {{{:ws, workspace_id, :_}, :_}, [], [true]},
        {{{:space, workspace_id, :_, :_}, :_}, [], [true]}
      ])
    end

    :ok
  end

  @doc "Clears all ETS deltas (intended for tests)."
  def reset_for_test do
    if :ets.whereis(@ets_table) != :undefined do
      :ets.delete_all_objects(@ets_table)
    end

    :ok
  end

  @doc "Flushes accumulated deltas into existing `workspace_usage` rows."
  def flush_all do
    if :ets.whereis(@ets_table) != :undefined do
      workspace_ids =
        @ets_table
        |> :ets.tab2list()
        |> Enum.map(fn
          {{:ws, ws_id, _}, _} -> ws_id
          {{:space, ws_id, _, _}, _} -> ws_id
          _ -> nil
        end)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      Enum.each(workspace_ids, &flush_workspace/1)
    end

    :ok
  end

  def flush_workspace(workspace_id) when is_binary(workspace_id) do
    deltas = workspace_deltas(workspace_id)
    spaces = space_deltas(workspace_id)

    has_delta? =
      deltas.db_bytes != 0 or deltas.file_bytes != 0 or
        Enum.any?(spaces, fn {_id, %{db_bytes: d, file_bytes: f}} -> d != 0 or f != 0 end)

    if has_delta? and Repo.exists?(from u in WorkspaceUsage, where: u.workspace_id == ^workspace_id) do
      clear_workspace(workspace_id)
      now = DateTime.utc_now()

      from(u in WorkspaceUsage, where: u.workspace_id == ^workspace_id)
      |> Repo.update_all(
        set: [updated_at: now],
        inc: [
          db_bytes: deltas.db_bytes,
          pages_bytes: deltas.pages_bytes,
          tables_bytes: deltas.tables_bytes,
          apps_bytes: deltas.apps_bytes,
          messages_bytes: deltas.messages_bytes,
          history_bytes: deltas.history_bytes,
          agents_bytes: deltas.agents_bytes,
          file_bytes: deltas.file_bytes
        ]
      )

      Enum.each(spaces, fn {space_id, %{db_bytes: db_d, file_bytes: file_d}} ->
        if db_d != 0 or file_d != 0 do
          from(s in WorkspaceSpaceUsage,
            where: s.workspace_id == ^workspace_id and s.space_id == ^space_id
          )
          |> Repo.update_all(
            set: [updated_at: now],
            inc: [db_bytes: db_d, file_bytes: file_d]
          )
        end
      end)
    end

    :ok
  end

  ## GenServer callbacks

  @impl true
  def init(_opts) do
    ensure_table()

    if Application.get_env(:backend, :usage_tracker_flush_enabled, true) do
      schedule_flush()
    end

    {:ok, %{}}
  end

  @impl true
  def handle_info(:flush, state) do
    try do
      flush_all()
    rescue
      error ->
        Logger.warning("Usage tracker flush failed: #{Exception.message(error)}")
    end

    schedule_flush()
    {:noreply, state}
  end

  defp schedule_flush do
    Process.send_after(self(), :flush, @flush_interval_ms)
  end

  defp lookup(key) do
    case :ets.lookup(@ets_table, key) do
      [{^key, val}] -> val
      [] -> 0
    end
  end

  defp ensure_table do
    if :ets.whereis(@ets_table) == :undefined do
      try do
        :ets.new(@ets_table, [:named_table, :public, :set, write_concurrency: true])
      rescue
        ArgumentError -> :ok
      end
    end
  end

  defp zero_deltas do
    %{
      pages_bytes: 0,
      tables_bytes: 0,
      apps_bytes: 0,
      messages_bytes: 0,
      history_bytes: 0,
      agents_bytes: 0,
      db_bytes: 0,
      file_bytes: 0
    }
  end
end
