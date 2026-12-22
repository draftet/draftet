defmodule Backend.WorkspaceDelivery.PageWorker do
  @moduledoc """
  Answers the sidebar's changed pages for some of a workspace's online users, and sends each of
  their sessions its part (`Backend.WorkspaceDelivery.Session`). The dispatcher reads a batch
  of changed pages once, in one snapshot, with their bindings, and gives every worker the part
  about its users (`Backend.Authz.Classes.slice/2`); the workers answer in parallel. A user stays
  with one worker while online, so their sessions get the batches in order.

  The dispatcher starts as many as its users need, so a small workspace has one
  (`Backend.WorkspaceDelivery.Dispatcher`), and links them: they go down together. When users
  leave, it moves the users of the emptiest worker to the others and stops it (`move/3`).

  Rows come encoded once for everyone, as JSON without the user's capabilities and its closing
  brace; a worker appends those. Pieces this large are shared between processes, not copied.
  """

  use GenServer

  alias Backend.Authz
  alias Backend.Authz.Classes

  def start_link(workspace_id, dispatcher),
    do: GenServer.start_link(__MODULE__, {workspace_id, dispatcher})

  @doc "A session of `user_id` came online; the user's principal comes with `principals/2`."
  def add_session(pid, user_id, session_pid), do: send(pid, {:add_session, user_id, session_pid})

  @doc "A session went; the user leaves with their last one."
  def remove_session(pid, user_id, session_pid),
    do: send(pid, {:remove_session, user_id, session_pid})

  @doc "Who users are now (`Backend.Authz.user_principals/2`)."
  def principals(pid, principals), do: send(pid, {:principals, principals})

  @doc "A batch of changed pages, the part of it about the worker's users (`Backend.WorkspaceDelivery.Dispatcher`)."
  def pages(pid, epoch, batch), do: send(pid, {:pages, epoch, batch})

  @doc """
  Moves `user_ids` from worker `from` to `to`, keeping their order: `from` hands them over after
  what it has before, and `to` answers nothing before it has them.
  """
  def move(from, to, user_ids) do
    ref = make_ref()
    send(to, {:take_over, ref})
    send(from, {:hand_over, ref, to, user_ids})
  end

  def stop(pid), do: send(pid, :stop)

  @impl true
  def init({workspace_id, dispatcher}) do
    {:ok,
     %{
       workspace_id: workspace_id,
       dispatcher: dispatcher,
       sessions: %{},
       principals: %{},
       by_type: %{},
       by_group: %{},
       access: %{}
     }}
  end

  @impl true
  def handle_info({:add_session, user_id, session_pid}, state) do
    {:noreply,
     put_in(state.sessions[user_id], [session_pid | Map.get(state.sessions, user_id, [])])}
  end

  def handle_info({:remove_session, user_id, session_pid}, state) do
    case List.delete(Map.get(state.sessions, user_id, []), session_pid) do
      [] -> {:noreply, forget(%{state | sessions: Map.delete(state.sessions, user_id)}, user_id)}
      pids -> {:noreply, put_in(state.sessions[user_id], pids)}
    end
  end

  def handle_info({:principals, principals}, state) do
    state =
      Enum.reduce(principals, state, fn {user_id, principal}, state ->
        if Map.has_key?(state.sessions, user_id),
          do: state |> forget(user_id) |> remember(user_id, principal),
          else: state
      end)

    {:noreply, state}
  end

  # Answered, so the dispatcher sends no more while this one is behind.
  def handle_info({:pages, epoch, batch}, state) do
    state = send_pages(state, epoch, batch)
    send(state.dispatcher, {:pages_done, self()})
    {:noreply, state}
  end

  def handle_info({:hand_over, ref, to, user_ids}, state) do
    users = Map.new(user_ids, &{&1, {state.sessions[&1], state.principals[&1]}})
    send(to, {:handed_over, ref, users})

    state =
      Enum.reduce(user_ids, state, fn user_id, state ->
        forget(%{state | sessions: Map.delete(state.sessions, user_id)}, user_id)
      end)

    {:noreply, state}
  end

  # Batches for the users coming wait behind the ones `from` still has for them. The workers are
  # linked through the dispatcher: if `from` dies, this one does too.
  def handle_info({:take_over, ref}, state) do
    receive do
      {:handed_over, ^ref, users} ->
        state =
          for {user_id, {sessions, principal}} <- users, sessions != nil, reduce: state do
            state ->
              state = put_in(state.sessions[user_id], sessions)
              if principal, do: remember(state, user_id, principal), else: state
          end

        {:noreply, state}
    end
  end

  def handle_info(:stop, state), do: {:stop, :normal, state}

  defp remember(state, user_id, principal) do
    state = %{state | principals: Map.put(state.principals, user_id, principal)}

    case principal do
      %{member: %{account_type: type}, groups: groups} ->
        %{
          state
          | by_type: add_to(state.by_type, type, user_id),
            by_group: Enum.reduce(groups, state.by_group, &add_to(&2, &1, user_id))
        }

      _inactive ->
        state
    end
  end

  defp forget(state, user_id) do
    {principal, principals} = Map.pop(state.principals, user_id)
    state = %{state | principals: principals}

    case principal do
      %{member: %{account_type: type}, groups: groups} ->
        %{
          state
          | by_type: remove_from(state.by_type, type, user_id),
            by_group: Enum.reduce(groups, state.by_group, &remove_from(&2, &1, user_id))
        }

      _ ->
        state
    end
  end

  # Each session gets its account type's rows, encoded for all users by the dispatcher, then
  # those where its user sees more (the client applies them in order, later wins), what it lost,
  # and what every session gets.
  defp send_pages(state, epoch, batch) do
    context = %{principals: state.principals, by_type: state.by_type, by_group: state.by_group}
    answers = Classes.evaluate(batch.described, context, batch.resources)
    blocks = Enum.map(batch.described, & &1.block)
    users = Classes.visible(answers, blocks, []).users
    {access, state} = access_json(state, users)

    for {user_id, session_pids} <- state.sessions,
        %{member: %{account_type: type}} <- [state.principals[user_id]] do
      own =
        case Map.fetch(users, user_id) do
          {:ok, visible} ->
            [
              {for({block, _mask} <- visible, do: {block.id, batch.versions[block.id]}),
               for({block, mask} <- visible, do: [batch.rows[block.id], access[mask]])}
            ]

          :error ->
            []
        end

      pages =
        case Map.fetch(batch.defaults, type) do
          {:ok, default} -> [default | own]
          :error -> own
        end

      lost = Map.get(batch.lost, user_id, [])

      if pages != [] or lost != [] or batch.common? do
        change = %{pages: pages, common: batch.common, lost: lost}
        for pid <- session_pids, do: send(pid, {:workspace_pages_changed, epoch, change})
      end
    end

    state
  end

  # The end of a row with the user's capabilities, per mask, kept: few masks occur.
  defp access_json(state, users) do
    access =
      for {_user_id, visible} <- users,
          {_block, mask} <- visible,
          not Map.has_key?(state.access, mask),
          into: state.access,
          do: {mask, access_suffix(mask)}

    {access, %{state | access: access}}
  end

  @doc "How a row encoded without its capabilities ends with `mask` (`Backend.WorkspaceDelivery.Dispatcher`)."
  def access_suffix(mask), do: [",\"access\":", Jason.encode!(Authz.encode_mask(mask)), "}"]

  defp add_to(sets, key, user_id),
    do: Map.update(sets, key, MapSet.new([user_id]), &MapSet.put(&1, user_id))

  defp remove_from(sets, key, user_id) do
    case Map.fetch(sets, key) do
      {:ok, set} ->
        set = MapSet.delete(set, user_id)
        if MapSet.size(set) == 0, do: Map.delete(sets, key), else: Map.put(sets, key, set)

      :error ->
        sets
    end
  end
end
