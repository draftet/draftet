defmodule BackendWeb.PageChannel do
  use Phoenix.Channel

  alias Backend.{Authz, Blocks, Workspaces}
  alias BackendWeb.Presence

  @max_cursor_bytes 1024

  intercept ["blocks_changed"]

  @impl true
  def join("page:" <> page_id, payload, socket) do
    user = socket.assigns.current_user

    with page when not is_nil(page) <- Blocks.get_block(page_id),
         workspace <- Workspaces.get_workspace!(page.workspace_id),
         true <- page.type in [:page, :table, :table_view, :conversation, :agent, :app],
         true <- Authz.can?(user, :view, page) do
      presence_id = presence_id(payload)
      if presence_id, do: send(self(), :track_presence)
      Phoenix.PubSub.subscribe(Backend.PubSub, Backend.Events.access_topic(workspace.id))

      {:ok,
       %{
         pageId: page.id,
         workspaceId: workspace.id
       }, socket |> assign(:page_id, page.id) |> assign(:presence_id, presence_id)}
    else
      _ -> {:error, %{reason: "unauthorized"}}
    end
  rescue
    Ecto.NoResultsError -> {:error, %{reason: "unauthorized"}}
  end

  @impl true
  def handle_info(:track_presence, socket) do
    user = socket.assigns.current_user

    {:ok, _ref} =
      Presence.track(socket, socket.assigns.presence_id, %{
        userId: user.id,
        name: user.name
      })

    push(socket, "presence_state", Presence.list(socket))
    {:noreply, socket}
  end

  # Who can see what changed: a user who can't see the page anymore gets nothing more of it.
  def handle_info(:access_changed, socket) do
    user = Backend.Repo.get(Backend.Accounts.WorkspaceUser, socket.assigns.current_user.id)
    page = Blocks.get_block(socket.assigns.page_id)

    if user && page && Authz.can?(user, :view, page),
      do: {:noreply, assign(socket, :current_user, user)},
      else: {:stop, :normal, socket}
  end

  # The tab's cursor: `blockId` with `anchor` and `head` as base64 Loro cursors, or `blockId: nil`
  # when it isn't editing. The others get it as it is and nothing keeps it: tabs send theirs only
  # while others are there, and again when one joins. In presence, each move would come with who
  # moved, twice, and go back to them too.
  @impl true
  def handle_in("cursor", payload, socket) do
    with presence_id when is_binary(presence_id) <- socket.assigns.presence_id,
         {:ok, cursor} <- cursor(payload) do
      broadcast_from!(socket, "cursor", Map.put(cursor, :presenceId, presence_id))
    end

    {:noreply, socket}
  end

  @impl true
  def handle_out("blocks_changed", payload, socket) do
    with page when not is_nil(page) <- Blocks.get_block(socket.assigns.page_id),
         true <- Authz.can?(socket.assigns.current_user, :view, page) do
      push(socket, "blocks_changed", payload)
      {:noreply, socket}
    else
      _ -> {:stop, :normal, socket}
    end
  end

  # A tab's own id, so several tabs of one user show as separate cursors.
  defp presence_id(%{"presenceId" => id}) when is_binary(id) and byte_size(id) in 1..64 do
    if String.match?(id, ~r/^[A-Za-z0-9-]+$/), do: id
  end

  defp presence_id(_payload), do: nil

  defp cursor(%{"blockId" => nil}), do: {:ok, %{blockId: nil, anchor: nil, head: nil}}

  defp cursor(%{"blockId" => block_id} = payload) do
    with {:ok, block_id} <- Ecto.UUID.cast(block_id),
         {:ok, anchor} <- encoded_cursor(payload["anchor"]),
         {:ok, head} <- encoded_cursor(payload["head"]) do
      {:ok, %{blockId: block_id, anchor: anchor, head: head}}
    end
  end

  defp cursor(_payload), do: :error

  defp encoded_cursor(nil), do: {:ok, nil}

  defp encoded_cursor(value) when is_binary(value) and byte_size(value) <= @max_cursor_bytes,
    do: {:ok, value}

  defp encoded_cursor(_value), do: :error
end
