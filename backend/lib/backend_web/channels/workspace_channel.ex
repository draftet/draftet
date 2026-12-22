defmodule BackendWeb.WorkspaceChannel do
  use Phoenix.Channel

  require Logger

  alias Backend.{Events, Messages, Notifications}
  alias Backend.Notifications.ClientActivity
  alias Backend.WorkspaceDelivery
  alias Backend.WorkspaceDelivery.Session
  alias BackendWeb.EditingRequests

  @request_events EditingRequests.events()

  @impl true
  def join("workspace:" <> workspace_id, payload, socket) do
    user = socket.assigns.current_user

    if user.workspace_id == workspace_id and user.status == "active" do
      {_, response} = resume_or_start(payload, workspace_id, user)

      # The client keeps the counts itself from here on: events after `unreadThrough` change
      # them. The counts leave out messages whose events come after it, numbered or not yet.
      unread_through = Events.latest_sequence(workspace_id)

      unread = %{
        unreadThrough: unread_through,
        unreadByConversation: Messages.unread_counts(user, workspace_id, unread_through),
        lastReadAtByConversation: Messages.channel_read_times(user, workspace_id),
        unreadNotificationsCount: Notifications.unread_count(user)
      }

      ClientActivity.join(workspace_id, user.id, payload)

      # Without its session the client would hear nothing more: it reconnects and starts over.
      session_monitor =
        case Registry.lookup(Backend.WorkspaceDelivery.SessionRegistry, response.sessionId) do
          [{pid, _value}] -> Process.monitor(pid)
          [] -> nil
        end

      {:ok, Map.merge(response, unread),
       socket
       |> assign(:workspace_delivery_session_id, response.sessionId)
       |> assign(:workspace_session_monitor, session_monitor)}
    else
      {:error, %{reason: "unauthorized"}}
    end
  end

  def handle_in("client:activity", payload, socket) when is_map(payload) do
    user = socket.assigns.current_user
    ClientActivity.update(user.workspace_id, user.id, payload)
    {:noreply, socket}
  end

  # The pages the client keeps besides the workspace's structure (`Backend.PageSync`); their
  # changes come as `pages.changed` too.
  @impl true
  def handle_in("pages:keep", %{"pageIds" => page_ids}, socket) when is_list(page_ids) do
    page_ids = page_ids |> Enum.filter(&match?({:ok, _}, Ecto.UUID.cast(&1))) |> Enum.take(10_000)
    Session.keep_pages(socket.assigns.workspace_delivery_session_id, page_ids)
    {:reply, :ok, socket}
  end

  # Live table queries (`Backend.LiveQueries`): results come in transitions,
  # `query:transition` with `queries` (`{id, result}` or `{id, error}`) and `syncs` (the tokens
  # of `query:sync` it answers). They end with the channel.
  # `queries` subscribed together, so their first results come together (`subscribe_all/4`).
  def handle_in("query:subscribe", %{"queries" => queries}, socket)
      when is_list(queries) and length(queries) <= 1_000 do
    user = socket.assigns.current_user

    if Enum.all?(queries, &valid_query?/1) do
      queries = Enum.map(queries, &{&1["id"], &1})
      :ok = Backend.LiveQueries.subscribe_all(user.workspace_id, user, queries)
      live = Map.merge(live_queries(socket), Map.new(queries))
      {:reply, :ok, assign(socket, :live_queries, live)}
    else
      {:reply, {:error, %{reason: "invalid query"}}, socket}
    end
  end

  def handle_in("query:unsubscribe", %{"id" => id}, socket) when is_binary(id) do
    Backend.LiveQueries.unsubscribe(socket.assigns.current_user.workspace_id, id)
    {:reply, :ok, assign(socket, :live_queries, Map.delete(live_queries(socket), id))}
  end

  def handle_in("query:sync", %{"token" => token}, socket) when is_binary(token) do
    Backend.LiveQueries.sync(socket.assigns.current_user.workspace_id, token)
    {:reply, :ok, socket}
  end

  # A mutation of an app's functions, or a write through one of its views (`Backend.Functions`),
  # in a process of its own: its result once committed. The client then waits for a transition
  # after it (`query:sync`).
  def handle_in("fn:mutation", %{"appId" => app_id, "name" => name} = payload, socket)
      when is_binary(app_id) and is_binary(name) do
    user = socket.assigns.current_user
    embed_block_id = payload["embedBlockId"]

    in_task(socket, fn ->
      Backend.Functions.mutate(
        user,
        app_id,
        name,
        payload["args"] || %{},
        payload["requestId"],
        embed_block_id: embed_block_id
      )
    end)
  end

  def handle_in("fn:action", %{"appId" => app_id, "name" => name} = payload, socket)
      when is_binary(app_id) and is_binary(name) do
    user = socket.assigns.current_user
    embed_block_id = payload["embedBlockId"]

    in_task(socket, fn ->
      Backend.Functions.action(
        user,
        app_id,
        name,
        payload["args"] || %{},
        embed_block_id: embed_block_id
      )
    end)
  end

  # What a page or embed showing an app needs (`Backend.Apps.describe/3`), and the apps one may
  # embed onto pages (`Backend.Apps.list_embeddable_apps/1`).
  def handle_in("app:describe", %{"appId" => app_id} = payload, socket) when is_binary(app_id) do
    reply =
      case Backend.Apps.describe(socket.assigns.current_user, app_id,
             embed_block_id: payload["embedBlockId"]
           ) do
        {:ok, app} -> {:ok, app}
        :forbidden -> {:error, %{error: "You can't use this app", httpStatus: 403}}
        {:error, message} -> {:error, %{error: message, httpStatus: 404}}
      end

    {:reply, reply, socket}
  end

  def handle_in("app:list", _payload, socket) do
    apps =
      for app <- Backend.Apps.list_embeddable_apps(socket.assigns.current_user),
          do: %{id: app.block_id, name: app.user.name}

    {:reply, {:ok, %{apps: apps}}, socket}
  end

  # Requests while editing (`BackendWeb.EditingRequests`), each answered by its own process, so a
  # large page sync doesn't hold up the others. A client sends its transactions one at a time.
  @impl true
  def handle_in(event, payload, socket) when event in @request_events do
    ref = socket_ref(socket)
    token = socket.assigns.session_token

    Task.Supervisor.start_child(BackendWeb.RequestSupervisor, fn ->
      reply(ref, answer(event, payload, token))
    end)

    {:noreply, socket}
  end

  defp in_task(socket, mutation) do
    ref = socket_ref(socket)

    Task.Supervisor.start_child(BackendWeb.RequestSupervisor, fn ->
      reply(ref, mutation_reply(mutation))
    end)

    {:noreply, socket}
  end

  defp mutation_reply(mutation) do
    case mutation.() do
      {:ok, result} -> {:ok, %{result: result}}
      :forbidden -> {:error, %{error: "You can't use this app", httpStatus: 403}}
      {:error, message} -> {:error, %{error: message, httpStatus: 422}}
    end
  rescue
    error ->
      Logger.error(Exception.format(:error, error, __STACKTRACE__))
      {:error, %{error: "The mutation failed", httpStatus: 500}}
  end

  defp answer(event, payload, token) do
    case EditingRequests.run(event, payload, token) do
      {:ok, body} -> {:ok, body}
      {:error, status, body} -> {:error, Map.put(body, :httpStatus, status)}
    end
  rescue
    error ->
      Logger.error(Exception.format(:error, error, __STACKTRACE__))
      {:error, %{status: "error", error: "Internal server error", httpStatus: 500}}
  end

  @impl true
  def handle_info({:workspace_session_envelope, envelope}, socket) do
    # A client that doesn't take what comes would keep it all in its socket's process, or in
    # this one: it is disconnected and resumes from its session when it connects again, or
    # starts over.
    limit = Application.get_env(:backend, :workspace_socket_queue_limit, 2_000)

    if queue_length(socket.transport_pid) >= limit or queue_length(self()) >= limit,
      do: Process.exit(socket.transport_pid, :kill)

    push(socket, "event", envelope)
    {:noreply, socket}
  end

  # The server with this channel's queries: watched, so they're subscribed again should it stop
  # without handing them on (`Backend.LiveQueries`).
  def handle_info({:live_queries_owner, _workspace_id, server}, socket) do
    case socket.assigns[:live_server] do
      {^server, _monitor} ->
        {:noreply, socket}

      previous ->
        if previous, do: Process.demonitor(elem(previous, 1), [:flush])
        {:noreply, assign(socket, :live_server, {server, Process.monitor(server)})}
    end
  end

  def handle_info({:live_transition, %{queries: queries, syncs: syncs}}, socket) do
    queries =
      Enum.map(queries, fn
        {id, {:ok, result}} -> %{id: id, result: result}
        {id, {:error, reason}} -> %{id: id, error: reason}
      end)

    push(socket, "query:transition", %{queries: queries, syncs: syncs})
    {:noreply, socket}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, socket)
      when monitor == socket.assigns.workspace_session_monitor,
      do: {:stop, :session_gone, socket}

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, socket)
      when is_map_key(socket.assigns, :live_server) and
             elem(socket.assigns.live_server, 1) == monitor do
    socket = assign(socket, :live_server, nil)
    user = socket.assigns.current_user
    queries = Map.to_list(live_queries(socket))

    if queries != [],
      do: :ok = Backend.LiveQueries.subscribe_all(user.workspace_id, user, queries)

    {:noreply, socket}
  end

  def handle_info({:DOWN, _monitor, :process, _pid, _reason}, socket), do: {:noreply, socket}

  defp live_queries(socket), do: Map.get(socket.assigns, :live_queries, %{})

  defp queue_length(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, length} -> length
      nil -> 0
    end
  end

  defp resume_or_start(payload, workspace_id, user) do
    session_id = Map.get(payload, "sessionId")
    last_sequence = Map.get(payload, "sequence", 0)
    after_workspace_sequence = Map.get(payload, "afterWorkspaceSequence")

    if is_binary(session_id) do
      case WorkspaceDelivery.resume_session(
             session_id,
             workspace_id,
             user,
             self(),
             last_sequence
           ) do
        {:ok, response} ->
          {:ok, response}

        {:error, _reason} ->
          {:ok, response} = WorkspaceDelivery.start_session(workspace_id, user, self())
          {:resync, %{response | resyncRequired: true}}
      end
    else
      WorkspaceDelivery.start_session(
        workspace_id,
        user,
        self(),
        after_workspace_sequence
      )
    end
  end

  defp valid_query?(%{"id" => id, "function" => %{"appId" => app_id, "name" => name} = function})
       when is_binary(id) and is_binary(app_id) and is_binary(name) do
    valid_embed? =
      case Map.get(function, "embedBlockId") do
        nil -> true
        "" -> true
        embed_id when is_binary(embed_id) -> match?({:ok, _}, Ecto.UUID.cast(embed_id))
        _ -> false
      end

    match?({:ok, _}, Ecto.UUID.cast(app_id)) and valid_embed?
  end

  defp valid_query?(%{"id" => id, "tableId" => table_id})
       when is_binary(id) and is_binary(table_id),
       do: match?({:ok, _}, Ecto.UUID.cast(table_id))

  defp valid_query?(_query), do: false
end
