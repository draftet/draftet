defmodule BackendWeb.BranchController do
  @moduledoc """
  Branch pages of a page: creating, listing, merging into the original, updating from it and
  closing (`Backend.Branches`). Changing a branch needs edit access to the original.
  """
  use BackendWeb, :controller

  alias Backend.{Authz, Branches, Repo}
  alias Backend.Blocks.Block
  alias Backend.PageMerge.Conflict
  alias BackendWeb.PageHistoryController

  @doc "The page's open branches, and the branch it is the copy of, if it is one."
  def index(conn, %{"page_id" => page_id}) do
    user = conn.assigns.current_user

    with {:ok, page} <- page(user, page_id, :view) do
      own = Branches.for_branch_page(page.id)

      json(conn, %{
        branches: page.id |> Branches.list_open() |> Enum.map(&serialize_branch/1),
        branch: own && own |> Repo.preload([:creator, :page]) |> serialize_branch()
      })
    else
      {:error, status} -> error(conn, status)
    end
  end

  def create(conn, %{"page_id" => page_id} = params) do
    user = conn.assigns.current_user

    with {:ok, page} <- page(user, page_id, :edit_content),
         :ok <- not_a_branch(page) do
      name = params |> Map.get("name", "") |> String.trim()
      name = if name == "", do: "Untitled branch", else: String.slice(name, 0, 200)
      branch = user |> Branches.create!(page, name) |> Repo.preload(:creator)
      conn |> put_status(:created) |> json(%{branch: serialize_branch(branch)})
    else
      {:error, status} -> error(conn, status)
    end
  end

  @doc """
  What merging (`action: "merge"`) or updating from main (`"update"`) would do with the given
  resolutions, without doing it: the merged page, the conflicts left, and the changes to the page
  written to.
  """
  def preview(conn, %{"id" => id} = params) do
    user = conn.assigns.current_user

    with {:ok, branch} <- branch(user, id),
         :ok <- open(branch),
         {:ok, action} <- action(params["action"]),
         {:ok, resolutions} <- resolutions(params["resolutions"]) do
      preview = Branches.preview(branch, action, resolutions)

      json(conn, %{
        status: "preview",
        version: preview.version,
        conflicts: Enum.map(preview.conflicts, &serialize_conflict/1),
        blocks: serialize_blocks(preview.blocks),
        changes:
          Enum.map(preview.changes, fn change ->
            %{
              blockId: change.block_id,
              kind: change.kind,
              afterId: change.after_id,
              before:
                change.before &&
                  PageHistoryController.serialize_block(change.block_id, change.before),
              after: PageHistoryController.serialize_block(change.block_id, change.after)
            }
          end)
      })
    else
      {:error, status} -> error(conn, status)
    end
  end

  @doc """
  Merges, or updates from main, with the given resolutions. With the preview's `version`, refuses
  (409, `code: "stale"`) if either page changed since that preview.
  """
  def merge(conn, params), do: run(conn, params, &Branches.merge/4)
  def update(conn, params), do: run(conn, params, &Branches.update_from_main/4)

  def close(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    with {:ok, branch} <- branch(user, id) do
      case Branches.close(user, branch) do
        {:ok, branch} -> json(conn, %{status: "closed", branch: serialize_branch(branch)})
        {:error, reason} -> error(conn, reason)
      end
    else
      {:error, status} -> error(conn, status)
    end
  end

  defp run(conn, %{"id" => id} = params, fun) do
    user = conn.assigns.current_user

    with {:ok, branch} <- branch(user, id),
         {:ok, resolutions} <- resolutions(params["resolutions"]) do
      case fun.(user, branch, resolutions, version: version(params["version"])) do
        {:ok, branch} ->
          json(conn, %{status: "ok", branch: serialize_branch(branch)})

        {:conflicts, conflicts, blocks} ->
          json(conn, %{
            status: "conflicts",
            conflicts: Enum.map(conflicts, &serialize_conflict/1),
            blocks: serialize_blocks(blocks)
          })

        {:error, reason} ->
          error(conn, reason)
      end
    else
      {:error, status} -> error(conn, status)
    end
  end

  defp page(user, page_id, capability) do
    case Repo.get(Block, page_id) do
      nil -> {:error, :not_found}
      page -> if Authz.can?(user, capability, page), do: {:ok, page}, else: {:error, :forbidden}
    end
  rescue
    Ecto.Query.CastError -> {:error, :not_found}
  end

  defp branch(user, id) do
    with %{} = branch <- Branches.get(id),
         {:ok, _page} <- page(user, branch.page_id, :edit_content) do
      {:ok, Repo.preload(branch, :creator)}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp open(%{status: "open"}), do: :ok
  defp open(_branch), do: {:error, :not_open}

  defp version(version) when is_binary(version), do: version
  defp version(_version), do: nil

  defp action("merge"), do: {:ok, :merge}
  defp action("update"), do: {:ok, :update}
  defp action(_action), do: {:error, :invalid_action}

  defp serialize_blocks(blocks),
    do:
      Enum.map(blocks, fn {id, content} -> PageHistoryController.serialize_block(id, content) end)

  defp not_a_branch(page),
    do: if(Branches.for_branch_page(page.id), do: {:error, :branch_of_branch}, else: :ok)

  # `[{"blockId", "field", "choice": "main" | "branch" | "value", "spans"}]`
  defp resolutions(nil), do: {:ok, %{}}

  defp resolutions(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, %{}}, fn item, {:ok, acc} ->
      with %{"blockId" => block_id, "field" => field, "choice" => choice} when is_binary(block_id) <-
             item,
           {:ok, field} <- parse_field(field),
           {:ok, choice} <- parse_choice(choice, item["spans"]) do
        {:cont, {:ok, Map.put(acc, {block_id, field}, choice)}}
      else
        _invalid -> {:halt, {:error, :invalid_resolutions}}
      end
    end)
  end

  defp resolutions(_invalid), do: {:error, :invalid_resolutions}

  defp parse_field("property:" <> key), do: {:ok, {:property, key}}

  defp parse_field(field) when field in ~w(type alive place text),
    do: {:ok, String.to_existing_atom(field)}

  defp parse_field(_field), do: :error

  defp parse_choice("main", _spans), do: {:ok, :main}
  defp parse_choice("branch", _spans), do: {:ok, :branch}
  defp parse_choice("value", spans) when is_list(spans), do: {:ok, {:value, spans}}
  defp parse_choice(_choice, _spans), do: :error

  @doc false
  def serialize_branch(branch) do
    %{
      id: branch.id,
      name: branch.name,
      kind: branch.kind,
      status: branch.status,
      pageId: branch.page_id,
      branchPageId: branch.branch_page_id,
      createdBy: creator(branch),
      pageTitle: page_title(branch),
      insertedAt: branch.inserted_at
    }
  end

  defp creator(%{creator: %{id: id, name: name}}), do: %{id: id, name: name}
  defp creator(_branch), do: nil

  defp page_title(%{page: %Block{text: text}}), do: text
  defp page_title(_branch), do: nil

  defp serialize_conflict(%Conflict{} = conflict) do
    %{
      blockId: conflict.block_id,
      field: Branches.conflict_field(conflict),
      base: serialize_value(conflict.field, conflict.base),
      main: serialize_value(conflict.field, conflict.main),
      branch: serialize_value(conflict.field, conflict.branch)
    }
  end

  defp serialize_value(:place, %{} = place),
    do: %{parentId: place["parent_id"], after: place["after"]}

  defp serialize_value(_field, value), do: value

  defp error(conn, :not_found),
    do: conn |> put_status(:not_found) |> json(%{status: "error", error: "not found"})

  defp error(conn, :forbidden),
    do: conn |> put_status(:forbidden) |> json(%{status: "error", error: "forbidden"})

  defp error(conn, {:forbidden, _requirement}), do: error(conn, :forbidden)

  defp error(conn, :not_open),
    do: conn |> put_status(:conflict) |> json(%{status: "error", error: "branch is not open"})

  defp error(conn, :stale),
    do:
      conn
      |> put_status(:conflict)
      |> json(%{status: "error", code: "stale", error: "the pages changed since the preview"})

  defp error(conn, :busy),
    do:
      conn
      |> put_status(:conflict)
      |> json(%{status: "error", code: "busy", error: "The page is busy, try again"})

  defp error(conn, :branch_of_branch),
    do:
      conn
      |> put_status(:unprocessable_entity)
      |> json(%{status: "error", error: "a branch page can't be branched"})

  defp error(conn, :invalid_action),
    do: conn |> put_status(:bad_request) |> json(%{status: "error", error: "invalid action"})

  defp error(conn, :invalid_resolutions),
    do:
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: "invalid resolutions"})
end
