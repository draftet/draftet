defmodule Backend.WorkspaceDelivery.Dispatcher do
  use GenServer

  require Logger

  alias Backend.{Authz, Events, PageSync, Repo}
  alias Backend.Authz.Classes
  alias Backend.Events.Event
  alias Backend.Permissions.Capabilities

  alias Backend.WorkspaceDelivery.{
    Audience,
    DispatcherRegistry,
    Leases,
    PageWorker,
    Projector,
    Store
  }

  @page_size 100
  @number_batch 500
  # Changed pages read and sent at a time: what's after waits for the next drain, so sessions
  # joining and the lease don't wait for a long run of changes.
  @page_batch 500

  def child_spec(workspace_id) do
    %{
      id: {__MODULE__, workspace_id},
      start: {__MODULE__, :start_link, [workspace_id]},
      # Sessions, the coordinator and the recovery scan start it again when needed; restarting
      # it here would only add up crashes against the supervisor's limit.
      restart: :temporary
    }
  end

  def start_link(workspace_id), do: GenServer.start_link(__MODULE__, workspace_id)

  @doc """
  Subscribes a session of `user` to the events after `after_sequence`. Answers `{:ok, epoch,
  pages}`: changed pages come after the page sequence `pages`; the client catches up on those
  before (`Backend.PageSync.catch_up/3`).
  """
  def subscribe(pid, session_pid, user, after_sequence) do
    GenServer.call(pid, {:subscribe, session_pid, user, after_sequence})
  end

  def committed(pid, %Event{} = event), do: send(pid, {:committed, event})
  def recover(pid), do: send(pid, :recover)

  @impl true
  def init(workspace_id) do
    # So the lease is given up on a shutdown or a worker's crash too (`terminate/2`).
    Process.flag(:trap_exit, true)
    owner_id = Ecto.UUID.generate()
    lease_ms = config(:workspace_delivery_lease_ms, 15_000)

    case Store.claim(workspace_id, owner_id, lease_ms) do
      {:ok, epoch, last_sequence, checkpoint} ->
        case DispatcherRegistry.register(workspace_id, self(), epoch) do
          :ok ->
            Leases.hold(self(), workspace_id, owner_id, epoch)

            state = %{
              workspace_id: workspace_id,
              owner_id: owner_id,
              owner_epoch: epoch,
              checkpoint: checkpoint,
              # Numbered so far (`Store.number/4`); events up to it can be delivered.
              last_sequence: last_sequence,
              # Committed events not numbered yet, in the order they arrived, and whether to
              # look for ones whose message was lost (after a crash, or a start).
              arrived: [],
              scan: true,
              # Changed pages are read from `page_versions` after this, for every session. A
              # session that had less when this dispatcher took over has its client catch up.
              page_position: PageSync.latest(workspace_id),
              # Grant changes counted when they were last read; what changed since is reloaded
              # (`PageSync.access_changes_since/2`).
              access_changes: elem(PageSync.access_changes_since(workspace_id, nil), 0),
              numbered_events: %{},
              drain_scheduled: false,
              sessions: %{},
              monitors: %{},
              # Who each conversation's events are for, among the users online.
              audience: Audience.new(workspace_id),
              # Who answers each online user's pages (`PageWorker`), and how many users each has.
              workers: %{},
              user_workers: %{},
              # Batches sent to each worker it hasn't answered yet: no more are read while one is
              # behind, so their mailboxes stay short.
              unacked: %{}
            }

            {:ok, schedule_drain(state)}

          {:error, :taken} ->
            Store.release(workspace_id, owner_id, epoch)
            {:stop, :registry_taken}
        end

      {:error, :owned} ->
        {:stop, :owned}
    end
  end

  @impl true
  def handle_call({:subscribe, session_pid, user, after_sequence}, _from, state) do
    state = drop_session(state, session_pid)

    # Without sessions, changed pages aren't read (`dispatch_page_changes/1`): the first one's
    # client catches up to now instead.
    state =
      if map_size(state.sessions) == 0,
        do: %{state | page_position: PageSync.latest(state.workspace_id)},
        else: state

    monitor = Process.monitor(session_pid)
    state = assign_worker(state, user.id, session_pid)

    sessions =
      Map.put(state.sessions, session_pid, %{
        user_id: user.id,
        cursor: max(after_sequence, 0),
        monitor: monitor
      })

    state = %{
      state
      | sessions: sessions,
        monitors: Map.put(state.monitors, monitor, session_pid),
        audience: Audience.add_user(state.audience, user)
    }

    {:reply, {:ok, state.owner_epoch, position_sequence(state.page_position)},
     schedule_drain(state)}
  end

  @impl true
  def handle_info({:committed, %Event{workspace_id: workspace_id} = event}, state)
      when workspace_id == state.workspace_id do
    {:noreply, schedule_drain(%{state | arrived: [event | state.arrived]})}
  end

  def handle_info({:committed, %Event{}}, state), do: {:noreply, state}

  def handle_info(:recover, state) do
    {:noreply, schedule_drain(%{state | scan: true})}
  end

  def handle_info({:notify_pages_stale, user_ids}, state) do
    state = sync_access(state)
    target_set = if is_list(user_ids), do: MapSet.new(user_ids), else: :all

    for {session_pid, %{user_id: uid}} <- state.sessions,
        target_set == :all or MapSet.member?(target_set, uid) do
      send(session_pid, :pages_stale)
    end

    {:noreply, state}
  end

  def handle_info(:drain, state) do
    case number_arrived(%{state | drain_scheduled: false}) do
      {:ok, state} -> deliver(state)
      {:error, :lost_lease} -> {:stop, :lost_lease, state}
    end
  end

  # Renewed with the node's other leases (`Leases`); `:renew` renews this one alone, now.
  def handle_info(:renewed, state), do: renewed(state)
  def handle_info(:lost_lease, state), do: {:stop, :lost_lease, state}

  def handle_info(:renew, state) do
    case Store.renew(
           state.workspace_id,
           state.owner_id,
           state.owner_epoch,
           config(:workspace_delivery_lease_ms, 15_000)
         ) do
      :ok -> renewed(state)
      {:error, :lost_lease} -> {:stop, :lost_lease, state}
    end
  end

  def handle_info(:idle_check, state) do
    if map_size(state.sessions) == 0 and state.checkpoint >= state.last_sequence and
         state.arrived == [] and Store.unnumbered_event_ids(state.workspace_id, 1) == [] do
      {:stop, :normal, state}
    else
      {:noreply, schedule_drain(%{state | scan: true})}
    end
  end

  # A worker stopped after its users went; one that crashed took batches with it.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  def handle_info({:pages_done, pid}, state) do
    unacked =
      case Map.fetch(state.unacked, pid) do
        {:ok, count} when count > 1 -> Map.put(state.unacked, pid, count - 1)
        _ -> Map.delete(state.unacked, pid)
      end

    {:noreply, schedule_drain(%{state | unacked: unacked})}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Map.fetch(state.monitors, monitor) do
      :error -> {:noreply, state}
      {:ok, session_pid} -> {:noreply, schedule_drain(drop_session(state, session_pid))}
    end
  end

  @impl true
  def terminate(_reason, state) do
    Leases.drop(self())
    Store.release(state.workspace_id, state.owner_id, state.owner_epoch)
  rescue
    _ -> :ok
  end

  # Without sessions there's nobody to send to: its idle check looks for what it missed.
  defp renewed(state) when map_size(state.sessions) == 0, do: {:noreply, state}

  defp renewed(state) do
    # Sessions only see the events that are for them: how far they got in the others too, so
    # one taking over doesn't go through those again.
    for {pid, session} <- state.sessions,
        do: send(pid, {:workspace_cursor, state.owner_epoch, session.cursor})

    # Also finds pages changed by transactions that appended no event, and events whose
    # message never came.
    state = dispatch_page_changes(state)
    {:noreply, schedule_drain(%{state | scan: true})}
  end

  # Numbers what arrived since the last drain in one transaction, in arrival order: writers
  # don't take numbers themselves, so they never wait for each other.
  defp number_arrived(%{arrived: [], scan: false} = state), do: {:ok, state}

  defp number_arrived(state) do
    arrived = state.arrived |> Enum.reverse() |> Enum.uniq_by(& &1.id)
    arrived_ids = Enum.map(arrived, & &1.id)

    scanned =
      if state.scan,
        do: Store.unnumbered_event_ids(state.workspace_id, @number_batch),
        else: []

    # Ones found by scanning missed their message, so they committed before what arrived.
    ids = Enum.uniq(scanned ++ arrived_ids)
    number_ids(state, arrived, scanned, ids)
  end

  defp number_ids(state, _arrived, _scanned, []), do: {:ok, %{state | arrived: [], scan: false}}

  defp number_ids(state, arrived, scanned, ids) do
    case Store.number(state.workspace_id, state.owner_id, state.owner_epoch, ids) do
      {:ok, {numbered, last_sequence}} ->
        by_id = Map.new(arrived, &{&1.id, &1})

        # Scanned events aren't in memory; delivery reads them from the log.
        numbered_events =
          Enum.reduce(numbered, state.numbered_events, fn {id, sequence}, events ->
            case Map.fetch(by_id, id) do
              {:ok, event} -> Map.put(events, sequence, %{event | sequence: sequence})
              :error -> events
            end
          end)

        {:ok,
         %{
           state
           | arrived: [],
             scan: length(scanned) == @number_batch,
             last_sequence: last_sequence,
             numbered_events: numbered_events
         }}

      {:error, :lost_lease} = error ->
        error
    end
  end

  defp deliver(state) do
    after_sequence = replay_start(state)
    {events, state} = next_batch(state, after_sequence)

    # Grants changed before any of these events committed are in the log by now: who they are
    # for is decided with them, whether their authorization events came first or not.
    state = if events == [], do: state, else: sync_access(state)
    state = events |> Enum.reduce(state, &dispatch_event/2) |> dispatch_page_changes()

    checkpoint_result =
      case List.last(events) do
        nil -> {:ok, state}
        event -> checkpoint(state, max(state.checkpoint, event.sequence))
      end

    with {:ok, state} <- checkpoint_result do
      state =
        cond do
          replay_start(state) < state.last_sequence or state.scan ->
            schedule_drain(state)

          map_size(state.sessions) == 0 and state.checkpoint >= state.last_sequence ->
            Process.send_after(self(), :idle_check, config(:workspace_delivery_idle_ms, 60_000))
            state

          true ->
            state
        end

      {:noreply, state}
    else
      {:error, :lost_lease} -> {:stop, :lost_lease, state}
    end
  end

  defp next_batch(state, after_sequence) do
    next_sequence = after_sequence + 1

    if Map.has_key?(state.numbered_events, next_sequence) do
      take_pending_batch(state, next_sequence, [])
    else
      events =
        Events.list_after(state.workspace_id, after_sequence,
          through_sequence: state.last_sequence,
          limit: @page_size
        )

      numbered_events = Enum.reduce(events, state.numbered_events, &Map.delete(&2, &1.sequence))
      {events, %{state | numbered_events: numbered_events}}
    end
  end

  defp take_pending_batch(state, _sequence, events) when length(events) == @page_size do
    {Enum.reverse(events), state}
  end

  defp take_pending_batch(state, sequence, events) when sequence > state.last_sequence do
    {Enum.reverse(events), state}
  end

  defp take_pending_batch(state, sequence, events) do
    case Map.pop(state.numbered_events, sequence) do
      {nil, _numbered_events} ->
        {Enum.reverse(events), state}

      {event, numbered_events} ->
        take_pending_batch(%{state | numbered_events: numbered_events}, sequence + 1, [
          event | events
        ])
    end
  end

  defp drop_session(state, session_pid) do
    case Map.pop(state.sessions, session_pid) do
      {nil, _sessions} ->
        state

      {session, sessions} ->
        Process.demonitor(session.monitor, [:flush])
        audience = Audience.remove_user(state.audience, session.user_id)

        %{
          state
          | sessions: sessions,
            monitors: Map.delete(state.monitors, session.monitor),
            audience: audience
        }
        |> release_worker(session.user_id, session_pid)
    end
  end

  # A user's sessions go to one worker while the user is online, so they get pages in order.
  # A new user goes to a worker with room, or a new one: as many as the users need.
  defp assign_worker(state, user_id, session_pid) do
    {pid, state} =
      case Map.fetch(state.user_workers, user_id) do
        {:ok, pid} ->
          {pid, state}

        :error ->
          {pid, state} = worker_with_room(state)

          {pid,
           %{
             state
             | user_workers: Map.put(state.user_workers, user_id, pid),
               workers: Map.update!(state.workers, pid, &(&1 + 1))
           }}
      end

    PageWorker.add_session(pid, user_id, session_pid)
    state
  end

  defp worker_with_room(state) do
    room = worker_room()

    state.workers
    |> Enum.filter(fn {_pid, users} -> users < room end)
    |> Enum.min_by(&elem(&1, 1), fn -> nil end)
    |> case do
      {pid, _users} ->
        {pid, state}

      nil ->
        {:ok, pid} = PageWorker.start_link(state.workspace_id, self())
        {pid, %{state | workers: Map.put(state.workers, pid, 0)}}
    end
  end

  # A worker without users stops.
  defp release_worker(state, user_id, session_pid) do
    case Map.fetch(state.user_workers, user_id) do
      {:ok, pid} ->
        PageWorker.remove_session(pid, user_id, session_pid)

        if Map.has_key?(state.audience.users, user_id) do
          state
        else
          workers = Map.update!(state.workers, pid, &(&1 - 1))

          workers =
            if workers[pid] == 0 do
              PageWorker.stop(pid)
              Map.delete(workers, pid)
            else
              workers
            end

          merge_workers(%{
            state
            | workers: workers,
              user_workers: Map.delete(state.user_workers, user_id)
          })
        end

      :error ->
        state
    end
  end

  # With more workers than the users need, the emptiest one's users move to the others, filling
  # the fullest first, and it stops. They have room: the others hold all users but the needed.
  defp merge_workers(state) do
    room = worker_room()
    needed = div(map_size(state.user_workers) + room - 1, room)

    if map_size(state.workers) > needed do
      {from, _users} = Enum.min_by(state.workers, &elem(&1, 1))
      moving = for {user_id, ^from} <- state.user_workers, do: user_id

      {workers, user_workers, []} =
        state.workers
        |> Map.delete(from)
        |> Enum.sort_by(&elem(&1, 1), :desc)
        |> Enum.reduce({%{}, state.user_workers, moving}, fn {pid, users},
                                                             {workers, owners, left} ->
          {ids, left} = Enum.split(left, room - users)
          if ids != [], do: PageWorker.move(from, pid, ids)
          owners = Enum.reduce(ids, owners, &Map.put(&2, &1, pid))
          {Map.put(workers, pid, users + length(ids)), owners, left}
        end)

      PageWorker.stop(from)
      merge_workers(%{state | workers: workers, user_workers: user_workers})
    else
      state
    end
  end

  defp worker_room, do: config(:workspace_page_users_per_worker, 1_000)

  defp position_sequence({sequence, _page_id}), do: sequence
  defp position_sequence(sequence), do: sequence

  # Only to the sessions whose user the event is for (`Audience`); they project it themselves,
  # in parallel, from what the dispatcher prepared once. Every session's cursor passes it.
  defp dispatch_event(event, state) do
    pending =
      Enum.filter(state.sessions, fn {_pid, session} -> session.cursor < event.sequence end)

    # Sent for the first time, not again to a session that was away.
    if pending != [] and event.sequence > state.checkpoint, do: measure_delay(event)

    audience = state.audience

    {prepared, recipients, audience} =
      if pending == [] do
        {%{}, %{}, audience}
      else
        prepare(event, audience)
      end

    message = message_for(event, prepared, recipients, state.owner_epoch)

    sessions =
      Enum.reduce(pending, state.sessions, fn {session_pid, session}, sessions ->
        case message do
          {:all, message} ->
            send(session_pid, message)

          {:shared, message} ->
            if Map.has_key?(recipients, session.user_id), do: send(session_pid, message)

          {:each, messages} ->
            if message = messages[session.user_id], do: send(session_pid, message)
        end

        Map.put(sessions, session_pid, %{session | cursor: event.sequence})
      end)

    %{state | sessions: sessions, audience: audience}
  end

  defp measure_delay(event) do
    delay = max(DateTime.diff(DateTime.utc_now(), event.inserted_at, :microsecond), 0)

    :telemetry.execute([:backend, :workspace_delivery, :event], %{
      duration: System.convert_time_unit(delay, :microsecond, :native)
    })
  end

  # What the sessions get of `event`: the same for all, the same for its recipients when what
  # they get doesn't depend on who they are (a message: built once, sessions only number it), or
  # one per user, shared by their sessions.
  defp message_for(event, prepared, :all, epoch),
    do: {:all, {:workspace_delivery, epoch, event.sequence, event, prepared}}

  defp message_for(event, prepared, recipients, epoch) do
    case Projector.shared_projection(event, prepared) do
      {projected, bytes} ->
        {:shared, {:workspace_projected, epoch, event.sequence, projected, bytes}}

      nil ->
        {:each,
         Map.new(recipients, fn {user_id, visible} ->
           context = Projector.for_session(prepared, visible)
           {user_id, {:workspace_delivery, epoch, event.sequence, event, context}}
         end)}
    end
  end

  # An event that can't be prepared is skipped, not retried: it would stop every event after it.
  # Without the database, the dispatcher stops; the next one tries again.
  defp prepare(event, audience) do
    prepared = Projector.prepare(event)
    {recipients, audience} = Audience.recipients(audience, event, prepared)
    {prepared, recipients, audience}
  rescue
    error in DBConnection.ConnectionError ->
      reraise error, __STACKTRACE__

    error ->
      :telemetry.execute([:backend, :workspace_delivery, :skipped], %{count: 1}, %{})

      Logger.error(
        "skipping workspace event #{event.id} (#{event.type}): " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {%{}, %{}, audience}
  end

  # The next pages changed since the last read, each session's part of them, read once for all
  # in one snapshot: the pages, who can see them and their losses agree. Workers answer them
  # for their users (`PageWorker`). More come with the next drain. Table rows and branch copies
  # only to the sessions keeping them, which check those themselves.
  # A worker behind answers, and the drain comes back here.
  defp dispatch_page_changes(state) when map_size(state.sessions) == 0, do: state

  defp dispatch_page_changes(state) do
    if Enum.any?(state.unacked, fn {_pid, count} -> count >= 2 end),
      do: state,
      else: read_and_send_pages(state)
  end

  defp read_and_send_pages(state) do
    case read_pages(state) do
      {:none, state} ->
        state

      {:read, read, state} ->
        state = send_page_changes(state, read)
        {page_id, sequence} = List.last(read.versions)
        state = %{state | page_position: {sequence, page_id}}
        if read.more?, do: schedule_drain(state), else: state
    end
  end

  defp read_pages(state) do
    {:ok, result} =
      Repo.snapshot(fn ->
        case PageSync.changed_since_with_access(
               state.workspace_id,
               state.page_position,
               @page_batch
             ) do
          {[], _access_changes} ->
            {:none, state}

          {versions, access_changes} ->
            state =
              if access_changes == state.access_changes,
                do: state,
                else: sync_access(state)

            read = %{versions: versions, more?: length(versions) == @page_batch}
            {read, state} = read_access(state, read)
            {:read, read, state}
        end
      end)

    result
  end

  # What the sessions' parts are made of, all of it read in the snapshot.
  defp read_access(state, read) do
    {_page_id, through} = List.last(read.versions)
    after_sequence = position_sequence(state.page_position)
    versions = Map.new(read.versions)
    user_ids = Map.keys(state.user_workers)

    shared =
      PageSync.shared_changes(state.workspace_id, versions, user_ids, {after_sequence, through})

    resources = Authz.block_resources(shared.structure)
    audience = Audience.load_all(state.audience)
    described = Enum.map(shared.structure, &Classes.describe(&1, resources, audience.index))

    read =
      Map.merge(read, %{
        through: through,
        version_map: versions,
        shared: shared,
        described: described,
        resources: if(Enum.all?(described, & &1.keepable), do: %{}, else: resources)
      })

    {read, %{state | audience: audience}}
  end

  # Reloads what grant changes since the last changed (`Backend.PageSync.access_changes_since/2`):
  # the bindings they changed, and the users whose groups or account type they changed.
  defp sync_access(state) do
    {count, changes} = PageSync.access_changes_since(state.workspace_id, state.access_changes)

    changes = if changes == :none, do: %{users: [], bindings: []}, else: changes
    %{state | audience: Audience.grants_changed(state.audience, changes), access_changes: count}
  end

  defp send_page_changes(state, read) do
    %{shared: shared, described: described, version_map: versions} = read

    # Each row is encoded once, as the JSON the client gets but its capabilities and closing
    # brace: workers end it for each user (`PageWorker.access_suffix/1`). Sessions, their
    # buffers and the sockets pass these binaries on as they are; binaries this large are
    # shared, not copied (`Backend.WorkspaceDelivery.Session`).
    rows =
      Map.new(shared.structure, fn block ->
        json = Jason.encode!(PageSync.page_row(block, versions[block.id]))
        {block.id, binary_part(json, 0, byte_size(json) - 1)}
      end)

    # What an account type sees, encoded once for all its users, the versions too.
    defaults =
      for type <- Map.keys(state.audience.by_type),
          visible =
            for(
              entry <- described,
              mask = Classes.default_mask(entry, type),
              Capabilities.includes?(mask, :view),
              do: {entry.block.id, mask}
            ),
          visible != [],
          into: %{} do
        json = for {id, mask} <- visible, do: [rows[id], PageWorker.access_suffix(mask)]

        {type,
         {:erlang.term_to_binary(for {id, _mask} <- visible, do: {id, versions[id]}),
          [IO.iodata_to_binary(Enum.intersperse(json, ","))]}}
      end

    # Sessions leave out what they have: up to `complete` they have all, the last sequence may
    # continue in the next batch.
    complete = if read.more?, do: read.through - 1, else: read.through

    common =
      :erlang.term_to_binary(%{
        removed: shared.gone,
        others: shared.others,
        other_parents: shared.other_parents,
        through: complete
      })

    {loaded, audience} = Audience.take_loaded(state.audience)
    worker_of = state.user_workers

    # Each worker gets the shares of its users only, split in one pass.
    shares =
      for entry <- described,
          {user_id, mask} <- entry.users,
          pid = Map.get(worker_of, user_id),
          pid != nil,
          reduce: %{} do
        acc ->
          Map.update(acc, {pid, entry.block.id}, %{user_id => mask}, &Map.put(&1, user_id, mask))
      end

    by_worker = fn map ->
      for {user_id, value} <- map,
          pid = Map.get(worker_of, user_id),
          pid != nil,
          reduce: %{} do
        acc -> Map.update(acc, pid, %{user_id => value}, &Map.put(&1, user_id, value))
      end
    end

    loaded = by_worker.(loaded)
    lost = by_worker.(shared.lost)

    # Who answers needs only the ids of blocks secure views don't decide.
    described =
      Enum.map(described, fn entry ->
        if entry.keepable, do: %{entry | block: %{id: entry.block.id}}, else: entry
      end)

    unacked =
      for {pid, _users} <- state.workers, reduce: state.unacked do
        unacked ->
          if principals = loaded[pid], do: PageWorker.principals(pid, principals)

          PageWorker.pages(pid, state.owner_epoch, %{
            described:
              Enum.map(described, &%{&1 | users: Map.get(shares, {pid, &1.block.id}, %{})}),
            resources: read.resources,
            versions: versions,
            rows: rows,
            defaults: defaults,
            common: common,
            common?: shared.gone != [] or shared.others != %{},
            lost: Map.get(lost, pid, %{})
          })

          Map.update(unacked, pid, 1, &(&1 + 1))
      end

    %{state | audience: audience, unacked: unacked}
  end

  defp replay_start(state) do
    state.sessions
    |> Map.values()
    |> Enum.map(& &1.cursor)
    |> Enum.min(fn -> state.checkpoint end)
    |> min(state.checkpoint)
  end

  defp checkpoint(state, sequence) when sequence <= state.checkpoint, do: {:ok, state}

  defp checkpoint(state, sequence) do
    case Store.checkpoint(state.workspace_id, state.owner_id, state.owner_epoch, sequence) do
      :ok -> {:ok, %{state | checkpoint: sequence}}
      {:error, :lost_lease} = error -> error
    end
  end

  defp schedule_drain(%{drain_scheduled: true} = state), do: state

  defp schedule_drain(state) do
    send(self(), :drain)
    %{state | drain_scheduled: true}
  end

  defp config(key, default), do: Application.get_env(:backend, key, default)
end
