defmodule BackendWeb.SidebarController do
  use BackendWeb, :controller

  alias Backend.{Authz, Permissions, Sidebar, Workspaces}
  alias Backend.Blocks

  def show(conn, %{"workspaceId" => workspace_id}) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)
    unless Authz.can?(user, :view, workspace), do: raise(ArgumentError, "workspace access denied")

    response =
      Authz.with_cache(fn ->
        sidebar = Sidebar.list_for_user(workspace, user) |> filter_sidebar(user)
        serialize_sidebar(workspace, user, sidebar)
      end)

    json(conn, response)
  rescue
    error in [ArgumentError, Ecto.NoResultsError] ->
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})
  end

  defp serialize_sidebar(workspace, user, %{
         sections: sections,
         spaces: spaces,
         shared_pages: shared_pages,
         recent: recent
       }) do
    # The pages below the items are in the structure the client keeps (`Backend.PageSync`), with
    # the user's access on each.
    personal_space = Permissions.ensure_personal_space!(workspace, user.id)

    item_pages =
      Enum.flat_map(sections, fn section -> Enum.map(section.items, & &1.page) end) ++
        Enum.flat_map(spaces, & &1.pages) ++ shared_pages ++ Enum.map(recent, & &1.page)

    %{
      layout: user.sidebar_layout || %{"order" => [], "hidden" => []},
      access:
        Authz.access_snapshot(user, workspace,
          spaces: [personal_space | Enum.map(spaces, & &1.space)],
          resources: item_pages
        ),
      # Only Private has a space (the user's personal one); Favorites holds pages from any.
      sections:
        (Enum.map(sections, fn section ->
           %{
             id: section.id,
             workspaceId: section.workspace_id,
             userId: section.user_id,
             kind: section.kind,
             spaceId: personal_space_id(workspace, user, section.kind),
             canCreate: section.kind == "private",
             title: section.title,
             rank: section.rank,
             collapsed: section.collapsed,
             updatedAt: section.updated_at,
             items:
               Enum.map(section.items, fn item ->
                 %{
                   id: item.id,
                   sectionId: item.section_id,
                   pageBlockId: item.page_block_id,
                   rank: item.rank,
                   addedAt: item.added_at,
                   updatedAt: item.updated_at,
                   page: Blocks.serialize(item.page)
                 }
               end)
           }
           |> Map.reject(fn {key, value} -> key == :spaceId and is_nil(value) end)
         end) ++
           [
             Enum.map(spaces, &serialize_space_section(workspace, user, &1)),
             serialize_shared_section(workspace, user, shared_pages),
             serialize_recent_section(workspace, user, recent)
           ])
        |> List.flatten()
    }
  end

  defp personal_space_id(workspace, user, "private") do
    Backend.Permissions.ensure_personal_space!(workspace, user.id).id
  end

  defp personal_space_id(_workspace, _user, _kind), do: nil

  defp filter_sidebar(
         %{
           sections: sections,
           spaces: spaces,
           shared_pages: shared_pages,
           recent: recent
         },
         user
       ) do
    %{
      sections:
        Enum.map(sections, fn section ->
          %{
            section
            | items:
                Enum.filter(
                  section.items,
                  # Private lists the user's own pages; Favorites any page they can see.
                  &((section.kind == "favorites" or personal_page_for?(&1.page, user)) and
                      Authz.can?(user, :view, &1.page))
                )
          }
        end),
      spaces:
        Enum.map(spaces, fn entry ->
          %{entry | pages: Enum.filter(entry.pages, &Authz.can?(user, :view, &1))}
        end),
      shared_pages: Enum.filter(shared_pages, &Authz.can?(user, :view, &1)),
      recent: Enum.filter(recent, &Authz.can?(user, :view, &1.page))
    }
  end

  defp serialize_space_section(workspace, user, %{space: space, pages: pages}) do
    now = DateTime.utc_now()
    section_id = "space:#{space.id}"

    %{
      id: section_id,
      workspaceId: workspace.id,
      userId: user.id,
      kind: "space",
      spaceId: space.id,
      canCreate: Authz.can?(user, :create_resource, space),
      title: space.name,
      rank: "b0",
      collapsed: false,
      updatedAt: now,
      items:
        Enum.with_index(pages)
        |> Enum.map(fn {page, index} ->
          %{
            id: "space:#{space.id}:#{page.id}",
            sectionId: section_id,
            pageBlockId: page.id,
            rank: "a#{index}",
            addedAt: page.inserted_at,
            updatedAt: page.updated_at,
            page: Blocks.serialize(page)
          }
        end)
    }
  end

  defp personal_page_for?(page, user) do
    case Backend.Repo.get(Backend.Permissions.Space, page.space_id) do
      %Backend.Permissions.Space{kind: "personal", owner_user_id: owner_id} -> owner_id == user.id
      _space -> false
    end
  end

  defp serialize_shared_section(workspace, user, pages) do
    now = DateTime.utc_now()
    section_id = "shared:#{workspace.id}:#{user.id}"

    %{
      id: section_id,
      workspaceId: workspace.id,
      userId: user.id,
      kind: "shared",
      canCreate: false,
      title: "Shared with me",
      rank: "c0",
      collapsed: false,
      updatedAt: now,
      items:
        Enum.with_index(pages)
        |> Enum.map(fn {page, index} ->
          %{
            id: "shared:#{page.id}",
            sectionId: section_id,
            pageBlockId: page.id,
            rank: "a#{index}",
            addedAt: page.inserted_at,
            updatedAt: page.updated_at,
            page: Blocks.serialize(page)
          }
        end)
    }
  end

  defp serialize_recent_section(workspace, user, []) do
    %{
      id: "recent:#{workspace.id}:#{user.id}",
      workspaceId: workspace.id,
      userId: user.id,
      kind: "recent",
      canCreate: false,
      title: "Last opened",
      rank: "z0",
      collapsed: false,
      updatedAt: DateTime.utc_now(),
      items: []
    }
  end

  defp serialize_recent_section(_workspace, _user, recent) do
    first = List.first(recent)

    %{
      id: "recent:#{first.workspace_id}:#{first.user_id}",
      workspaceId: first.workspace_id,
      userId: first.user_id,
      kind: "recent",
      canCreate: false,
      title: "Last opened",
      rank: "z0",
      collapsed: false,
      updatedAt:
        recent
        |> Enum.max_by(&DateTime.to_unix(&1.updated_at, :microsecond))
        |> Map.fetch!(:updated_at),
      items:
        Enum.map(recent, fn opened ->
          %{
            id: "recent:#{opened.page_block_id}",
            sectionId: "recent:#{opened.workspace_id}:#{opened.user_id}",
            pageBlockId: opened.page_block_id,
            rank: DateTime.to_iso8601(opened.last_opened_at),
            addedAt: opened.last_opened_at,
            updatedAt: opened.updated_at,
            page: Blocks.serialize(opened.page)
          }
        end)
    }
  end
end
