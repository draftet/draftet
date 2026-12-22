defmodule BackendWeb.PageHistoryController do
  @moduledoc """
  A page's update list, the page as it was at the end of an entry, and restoring it
  (`Backend.Activities`, `Backend.PageHistory`).
  """
  use BackendWeb, :controller

  import Ecto.Query

  alias Backend.{Activities, Authz, PageHistory, Repo}
  alias Backend.Blocks.Block

  def index(conn, %{"page_id" => page_id} = params) do
    user = conn.assigns.current_user

    with {:ok, page} <- page(user, page_id, :view) do
      {entries, more?} = Activities.list(page.id, before: parse_time(params["before"]))
      viewable = viewable_ids(user, page, Enum.flat_map(entries, & &1.edits))

      json(conn, %{
        entries:
          entries
          |> Enum.map(&serialize_entry(&1, viewable))
          |> Enum.reject(&(&1.edits == [])),
        hasMore: more?
      })
    else
      {:error, status} -> error(conn, status)
    end
  end

  def show_page(conn, %{"page_id" => page_id, "entry_id" => entry_id}) do
    user = conn.assigns.current_user

    with {:ok, page} <- page(user, page_id, :view),
         {:ok, at} <- entry_end(page, entry_id) do
      blocks = PageHistory.page_at(page, at)

      viewable =
        viewable_ids(user, page, Enum.map(blocks, fn {id, _content} -> %{block_id: id} end))

      json(conn, %{
        pageId: page.id,
        entryId: entry_id,
        blocks:
          for(
            {id, content} <- blocks,
            MapSet.member?(viewable, id),
            do: serialize_block(id, content)
          )
      })
    else
      {:error, status} -> error(conn, status)
    end
  end

  def restore(conn, %{"page_id" => page_id, "entry_id" => entry_id}) do
    user = conn.assigns.current_user

    with {:ok, page} <- page(user, page_id, :edit_content),
         {:ok, at} <- entry_end(page, entry_id) do
      case PageHistory.restore(user, page, at) do
        {:ok, :unchanged} -> json(conn, %{status: "ok", restored: false})
        {:ok, _transaction} -> json(conn, %{status: "ok", restored: true})
        {:error, {:forbidden, _requirement}} -> error(conn, :forbidden)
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

  defp entry_end(page, entry_id) do
    case Activities.entry_end(page.id, entry_id) do
      nil -> {:error, :not_found}
      at -> {:ok, at}
    end
  rescue
    Ecto.Query.CastError -> {:error, :not_found}
  end

  # The edited blocks the user may see; restricted subpages and their titles stay hidden.
  defp viewable_ids(user, page, edits) do
    ids = edits |> Enum.map(& &1.block_id) |> Enum.uniq()

    Repo.all(from b in Block, where: b.workspace_id == ^page.workspace_id and b.id in ^ids)
    |> Authz.filter_viewable_blocks(user)
    |> MapSet.new(& &1.id)
  end

  defp serialize_entry(entry, viewable) do
    %{
      id: entry.id,
      actor: entry.actor && %{id: entry.actor.id, name: entry.actor.name},
      startedAt: entry.started_at,
      endedAt: entry.ended_at,
      edits:
        for edit <- entry.edits, MapSet.member?(viewable, edit.block_id) do
          %{
            blockId: edit.block_id,
            kind: edit.kind,
            before: edit.value_before && serialize_content(edit.value_before),
            after: serialize_content(edit.value_after)
          }
        end
    }
  end

  @doc false
  def serialize_block(id, content), do: Map.put(serialize_content(content), :id, id)

  defp serialize_content(content) do
    %{
      type: content["type"],
      alive: content["alive"],
      parentId: content["parent_id"],
      children: content["children"],
      properties: content["properties"],
      text: Activities.plain_text(content["text_spans"]),
      textSpans: content["text_spans"]
    }
  end

  defp parse_time(nil), do: nil

  defp parse_time(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _offset} -> time
      _invalid -> nil
    end
  end

  defp error(conn, :not_found),
    do: conn |> put_status(:not_found) |> json(%{status: "error", error: "not found"})

  defp error(conn, :forbidden),
    do: conn |> put_status(:forbidden) |> json(%{status: "error", error: "forbidden"})
end
