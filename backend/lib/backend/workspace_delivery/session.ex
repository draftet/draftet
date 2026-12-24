defmodule Backend.WorkspaceDelivery.Session do
  use GenServer

  import Ecto.Query

  alias Backend.{Events, PageSync, Repo, WorkspaceDelivery}
  alias Backend.Tables.Changes
  alias Backend.Blocks.Block
  alias Backend.WorkspaceDelivery.{Dispatcher, Projector}

  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :id)},
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary
    }
  end

  def start_new(workspace_id, user, channel_pid, after_workspace_sequence \\ nil) do
    id = Ecto.UUID.generate()
    latest_sequence = Events.latest_sequence(workspace_id)

    # Delivery runs in order for every session: one starting far back would hold up all the
    # others while it replays. Its client starts over instead.
    {source_sequence, resync_required} =
      cond do
        not is_integer(after_workspace_sequence) or after_workspace_sequence < 0 ->
          {latest_sequence, false}

        latest_sequence - after_workspace_sequence >
            config(:workspace_session_max_replay, 1_000) ->
          {latest_sequence, true}

        true ->
          {min(after_workspace_sequence, latest_sequence), false}
      end

    opts = [
      id: id,
      workspace_id: workspace_id,
      user: user,
      source_sequence: source_sequence
    ]

    with {:ok, pid} <-
           DynamicSupervisor.start_child(
             Backend.WorkspaceDelivery.SessionSupervisor,
             {__MODULE__, opts}
           ),
         {:ok, response} <- attach(pid, channel_pid, 0) do
      {:ok, %{response | resyncRequired: resync_required}}
    end
  end

  def resume(session_id, workspace_id, user, channel_pid, last_sequence)
      when is_binary(session_id) and is_integer(last_sequence) and last_sequence >= 0 do
    case Registry.lookup(Backend.WorkspaceDelivery.SessionRegistry, session_id) do
      [{pid, _value}] ->
        GenServer.call(
          pid,
          {:attach, workspace_id, user.id, channel_pid, last_sequence}
        )

      [] ->
        {:error, :session_expired}
    end
  end

  def resume(_session_id, _workspace_id, _user, _channel_pid, _last_sequence),
    do: {:error, :invalid_resume}

  @doc "The pages the client keeps besides the workspace's structure (`Backend.PageSync`)."
  def keep_pages(session_id, page_ids) do
    case Registry.lookup(Backend.WorkspaceDelivery.SessionRegistry, session_id) do
      [{pid, _value}] -> GenServer.cast(pid, {:keep_pages, page_ids})
      [] -> :ok
    end
  end

  def start_link(opts) do
    id = Keyword.fetch!(opts, :id)

    GenServer.start_link(__MODULE__, opts,
      name: {:via, Registry, {Backend.WorkspaceDelivery.SessionRegistry, id}}
    )
  end

  defp attach(pid, channel_pid, last_sequence) do
    GenServer.call(pid, {:attach_new, channel_pid, last_sequence})
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       id: Keyword.fetch!(opts, :id),
       workspace_id: Keyword.fetch!(opts, :workspace_id),
       user: Keyword.fetch!(opts, :user),
       source_sequence: Keyword.fetch!(opts, :source_sequence),
       sequence: 0,
       # What was sent, for a resume: `{envelope, bytes}`, oldest first.
       buffer: :queue.new(),
       buffer_count: 0,
       buffer_bytes: 0,
       channel_pid: nil,
       channel_monitor: nil,
       dispatcher_pid: nil,
       dispatcher_monitor: nil,
       owner_epoch: 0,
       expiry_timer: nil,
       # What changed of the pages and isn't sent yet, sent at most once per interval: the rows
       # of the changed pages the user can see, as the dispatcher encoded them (pieces of JSON,
       # latest change first; the client applies them in order), the ids of those deleted or lost, and
       # table rows and branch copies changed (`%{page_id => sequence}`), checked here when
       # kept. The client catches up on what came before the session. `pages_through` is the
       # page sequence it has the changes up to; when a new dispatcher goes on from later, the
       # client catches up again.
       kept_pages: MapSet.new(),
       changed_pages: [],
       removed_pages: MapSet.new(),
       other_pages: %{},
       # Tables the client keeps (`Backend.TableSync`): their changes come as `tables.changed`
       # with the pages.
       kept_tables: MapSet.new(),
       changed_tables: MapSet.new(),
       pages_through: nil,
       pages_timer: nil,
       pages_sent_at: nil
     }, {:continue, :subscribe}}
  end

  @impl true
  def handle_continue(:subscribe, state) do
    {:noreply, subscribe(state)}
  end

  @impl true
  def handle_call({:attach_new, channel_pid, 0}, _from, state) do
    state = attach_channel(state, channel_pid)
    {:reply, {:ok, ready_payload(state, 0, false)}, state}
  end

  def handle_call(
        {:attach, workspace_id, user_id, channel_pid, last_sequence},
        _from,
        state
      ) do
    cond do
      workspace_id != state.workspace_id or user_id != state.user.id ->
        {:reply, {:error, :session_mismatch}, state}

      last_sequence > state.sequence ->
        {:reply, {:error, :invalid_sequence}, state}

      not replay_available?(state, last_sequence) ->
        {:reply, {:error, :session_expired}, state}

      true ->
        state = attach_channel(state, channel_pid)

        for {envelope, _bytes} <- :queue.to_list(state.buffer),
            envelope.sequence > last_sequence,
            do: send(channel_pid, {:workspace_session_envelope, envelope})

        {:reply, {:ok, ready_payload(state, last_sequence, false)}, state}
    end
  end

  @impl true
  def handle_cast({:keep_pages, page_ids}, state) do
    kept_tables = kept_tables(state.workspace_id, page_ids)

    for id <- MapSet.difference(kept_tables, state.kept_tables),
        do: Phoenix.PubSub.subscribe(Backend.PubSub, Changes.topic(id))

    for id <- MapSet.difference(state.kept_tables, kept_tables),
        do: Phoenix.PubSub.unsubscribe(Backend.PubSub, Changes.topic(id))

    {:noreply, %{state | kept_pages: MapSet.new(page_ids), kept_tables: kept_tables}}
  end

  # A session that can't keep up would keep what comes in its mailbox: it stops, and its client
  # starts over (`BackendWeb.WorkspaceChannel`).
  @impl true
  def handle_info(message, state)
      when is_tuple(message) and tuple_size(message) > 0 and
             elem(message, 0) in [
               :workspace_pages_changed,
               :workspace_projected,
               :workspace_delivery
             ] do
    {:message_queue_len, queued} = Process.info(self(), :message_queue_len)

    if queued >= config(:workspace_session_queue_limit, 10_000),
      do: {:stop, :shutdown, state},
      else: handle_workspace(message, state)
  end

  def handle_info({:table_changed, table_id}, state) do
    if MapSet.member?(state.kept_tables, table_id),
      do:
        {:noreply,
         schedule_pages(%{state | changed_tables: MapSet.put(state.changed_tables, table_id)})},
      else: {:noreply, state}
  end

  def handle_info(:pages_stale, state) do
    state = deliver(state, state.source_sequence, %{type: "pages.stale", eventId: nil, data: %{}})

    state =
      if MapSet.size(state.kept_tables) == 0 do
        state
      else
        deliver(state, state.source_sequence, %{
          type: "tables.changed",
          eventId: nil,
          data: %{tableIds: MapSet.to_list(state.kept_tables)}
        })
      end

    {:noreply, state}
  end

  def handle_info(:send_pages, state) do
    state = %{state | pages_timer: nil, pages_sent_at: System.monotonic_time(:millisecond)}

    state =
      if MapSet.size(state.changed_tables) == 0 do
        state
      else
        tables = MapSet.to_list(state.changed_tables)

        %{state | changed_tables: MapSet.new()}
        |> deliver(state.source_sequence, %{
          type: "tables.changed",
          eventId: nil,
          data: %{tableIds: tables}
        })
      end

    kept_rows =
      PageSync.kept_changes(
        state.user,
        Map.take(state.other_pages, MapSet.to_list(state.kept_pages))
      )

    arrays =
      Enum.reverse(
        Enum.map(state.changed_pages, &elem(&1, 1)),
        if(kept_rows == [], do: [], else: [Enum.map(kept_rows, &Jason.encode!/1)])
      )

    bytes = IO.iodata_length(arrays)

    changes = %{
      pages: json_concat(arrays),
      removed:
        state.removed_pages
        |> MapSet.difference(MapSet.new(kept_rows, & &1.id))
        |> MapSet.to_list()
    }

    state = %{state | changed_pages: [], removed_pages: MapSet.new(), other_pages: %{}}

    if arrays == [] and changes.removed == [] do
      {:noreply, state}
    else
      {:noreply,
       deliver(
         state,
         state.source_sequence,
         %{type: "pages.changed", eventId: nil, data: changes},
         bytes
       )}
    end
  end

  # Events up to `cursor` were for others: a new dispatcher needn't go through them again.
  def handle_info({:workspace_cursor, epoch, cursor}, state) do
    if epoch < state.owner_epoch,
      do: {:noreply, state},
      else: {:noreply, %{state | source_sequence: max(state.source_sequence, cursor)}}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state)
      when monitor == state.channel_monitor do
    timer = Process.send_after(self(), :expire, config(:workspace_session_ttl_ms, 120_000))

    {:noreply, %{state | channel_pid: nil, channel_monitor: nil, expiry_timer: timer}}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state)
      when monitor == state.dispatcher_monitor do
    Process.send_after(self(), :resubscribe, 100)
    {:noreply, %{state | dispatcher_pid: nil, dispatcher_monitor: nil}}
  end

  def handle_info(:resubscribe, state), do: {:noreply, subscribe(state)}
  def handle_info(:expire, %{channel_pid: nil} = state), do: {:stop, :normal, state}
  def handle_info(:expire, state), do: {:noreply, %{state | expiry_timer: nil}}

  defp subscribe(state) do
    case WorkspaceDelivery.ensure_dispatcher(state.workspace_id) do
      {:ok, dispatcher_pid} ->
        case Dispatcher.subscribe(
               dispatcher_pid,
               self(),
               state.user,
               state.source_sequence
             ) do
          {:ok, epoch, pages} ->
            if state.dispatcher_monitor, do: Process.demonitor(state.dispatcher_monitor, [:flush])

            %{
              state
              | dispatcher_pid: dispatcher_pid,
                dispatcher_monitor: Process.monitor(dispatcher_pid),
                owner_epoch: max(epoch || 0, state.owner_epoch)
            }
            |> pages_from(pages)
        end

      {:error, _reason} ->
        Process.send_after(self(), :resubscribe, 250)
        state
    end
  catch
    :exit, _reason ->
      Process.send_after(self(), :resubscribe, 250)
      state
  end

  # Sends to the client and keeps it for a resume, as many envelopes and bytes as configured:
  # a client resuming from before them starts over. `bytes` is about what the envelope's data
  # takes.
  defp deliver(state, workspace_sequence, projected, bytes \\ 256) do
    sequence = state.sequence + 1

    envelope = %{
      sessionId: state.id,
      sequence: sequence,
      workspaceSequence: workspace_sequence,
      type: projected.type,
      eventId: projected.eventId,
      data: projected.data
    }

    if state.channel_pid, do: send(state.channel_pid, {:workspace_session_envelope, envelope})

    trim_buffer(%{
      state
      | source_sequence: workspace_sequence,
        sequence: sequence,
        buffer: :queue.in({envelope, bytes}, state.buffer),
        buffer_count: state.buffer_count + 1,
        buffer_bytes: state.buffer_bytes + bytes
    })
  end

  # The oldest go while there are too many, or too many bytes; the newest stays.
  defp trim_buffer(state) do
    if state.buffer_count > config(:workspace_session_buffer_size, 500) or
         (state.buffer_bytes > config(:workspace_session_buffer_bytes, 8_000_000) and
            state.buffer_count > 1) do
      {{:value, {_envelope, bytes}}, buffer} = :queue.out(state.buffer)

      trim_buffer(%{
        state
        | buffer: buffer,
          buffer_count: state.buffer_count - 1,
          buffer_bytes: state.buffer_bytes - bytes
      })
    else
      state
    end
  end

  defp kept_tables(workspace_id, ids) do
    ids = Enum.filter(ids, &match?({:ok, _}, Ecto.UUID.cast(&1)))

    Repo.all(
      from b in Block,
        where: b.workspace_id == ^workspace_id and b.id in ^ids and b.type == :table,
        select: b.id
    )
    |> MapSet.new()
  end

  # The kept tables with changed rows. Who can see a row changes without a change of the table's
  # data, so its owner doesn't hear of it (`Backend.PageSync`).
  defp row_tables(%{kept_tables: kept}, %{other_parents: parents}),
    do: parents |> Enum.filter(&MapSet.member?(kept, &1)) |> MapSet.new()

  # From a dispatcher on a node of an older version: it doesn't say which, so any may have.
  defp row_tables(_state, %{others: others}) when others == %{}, do: MapSet.new()
  defp row_tables(%{kept_tables: kept}, _change), do: kept

  # Changed pages come after `pages` from the dispatcher subscribed to. A new session's client
  # catches up when it joins; when a new dispatcher goes on from after what this session had,
  # its client catches up on what's between (`pages.stale`).
  defp pages_from(%{pages_through: nil} = state, pages), do: %{state | pages_through: pages}

  defp pages_from(state, pages) when pages > state.pages_through do
    %{state | pages_through: pages}
    |> deliver(state.source_sequence, %{type: "pages.stale", eventId: nil, data: %{}})
  end

  defp pages_from(state, _pages), do: state

  # A change's rows: `{[{page_id, version}], pieces of JSON}`, the versions packed for those
  # shared by all users of an account type.
  defp decode_versions({versions, json}) when is_binary(versions),
    do: {:erlang.binary_to_term(versions), json}

  defp decode_versions(pages), do: pages

  # A change's rows, `{page ids, pieces}`, latest first; one a later change covers all of isn't
  # sent: a page changed again and again in an interval goes once.
  defp add_change(changes, _ids, []), do: changes

  defp add_change(changes, ids, json) do
    [{ids, json} | Enum.reject(changes, fn {earlier, _json} -> MapSet.subset?(earlier, ids) end)]
  end

  # The rows of the changes, in order, as one JSON array without decoding them: they are
  # encoded once for all sessions. Each change is a list of pieces of rows.
  defp json_concat([]), do: []

  defp json_concat(changes) do
    pieces =
      changes
      |> Enum.concat()
      |> Enum.reject(&(&1 == ""))
      |> Enum.intersperse(",")

    Jason.Fragment.new(["[", pieces, "]"])
  end

  # Right away when the last pages went out an interval ago, otherwise once it has passed.
  defp schedule_pages(%{pages_timer: timer} = state) when timer != nil, do: state

  defp schedule_pages(state) do
    interval = config(:workspace_page_changes_interval_ms, 2_000)
    now = System.monotonic_time(:millisecond)
    wait = if state.pages_sent_at, do: max(state.pages_sent_at + interval - now, 0), else: 0
    %{state | pages_timer: Process.send_after(self(), :send_pages, wait)}
  end

  defp attach_channel(state, channel_pid) do
    if state.channel_monitor, do: Process.demonitor(state.channel_monitor, [:flush])
    if state.expiry_timer, do: Process.cancel_timer(state.expiry_timer)

    %{
      state
      | channel_pid: channel_pid,
        channel_monitor: Process.monitor(channel_pid),
        expiry_timer: nil
    }
  end

  defp replay_available?(state, last_sequence) do
    first_buffered =
      case :queue.peek(state.buffer) do
        :empty -> state.sequence + 1
        {:value, {first, _bytes}} -> first.sequence
      end

    last_sequence >= first_buffered - 1
  end

  defp ready_payload(state, sequence, resync_required) do
    %{
      sessionId: state.id,
      sequence: sequence,
      workspaceSequence: state.source_sequence,
      resyncRequired: resync_required
    }
  end

  # What the dispatcher and the page workers send.
  defp handle_workspace({:workspace_pages_changed, epoch, _versions}, state)
       when epoch < state.owner_epoch,
       do: {:noreply, state}

  defp handle_workspace({:workspace_pages_changed, _epoch, encoded}, state) do
    change = :erlang.binary_to_term(encoded.common)
    chunks = Enum.map(encoded.pages, &decode_versions/1)
    versions = Enum.flat_map(chunks, &elem(&1, 0))
    json = Enum.flat_map(chunks, &elem(&1, 1))
    lost = encoded.lost

    sent = MapSet.new(versions, &elem(&1, 0))

    # A page lost and given back since comes as it is now; one sent and lost since is removed
    # after it.
    removed =
      for({page_id, _sequence} <- lost, do: page_id)
      |> Enum.concat(change.removed)
      |> MapSet.new()
      |> MapSet.difference(sent)

    tables = MapSet.union(state.changed_tables, row_tables(state, change))

    {:noreply,
     schedule_pages(%{
       state
       | changed_pages: add_change(state.changed_pages, sent, json),
         removed_pages: state.removed_pages |> MapSet.difference(sent) |> MapSet.union(removed),
         other_pages: Map.merge(state.other_pages, change.others),
         changed_tables: tables,
         pages_through: max(state.pages_through || 0, change.through)
     })}
  end

  # Built by the dispatcher, the same for every recipient (`Projector.shared_projection/2`).
  defp handle_workspace(
         {:workspace_projected, epoch, workspace_sequence, projected, bytes},
         state
       ) do
    cond do
      epoch < state.owner_epoch ->
        {:noreply, state}

      workspace_sequence <= state.source_sequence ->
        {:noreply, %{state | owner_epoch: max(epoch, state.owner_epoch)}}

      true ->
        state = %{state | owner_epoch: max(epoch, state.owner_epoch)}
        {:noreply, deliver(state, workspace_sequence, projected, bytes)}
    end
  end

  defp handle_workspace({:workspace_delivery, epoch, workspace_sequence, event, context}, state) do
    cond do
      epoch < state.owner_epoch ->
        {:noreply, state}

      workspace_sequence <= state.source_sequence ->
        {:noreply, %{state | owner_epoch: max(epoch, state.owner_epoch)}}

      true ->
        # The dispatcher sends only what the user can see, and which of it (`Audience`).
        projection = Projector.project(event, state.user, context)
        state = %{state | owner_epoch: max(epoch, state.owner_epoch)}

        case projection do
          :skip -> {:noreply, %{state | source_sequence: workspace_sequence}}
          {:deliver, projected} -> {:noreply, deliver(state, workspace_sequence, projected)}
        end
    end
  end

  defp config(key, default), do: Application.get_env(:backend, key, default)
end
