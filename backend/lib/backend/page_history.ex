defmodule Backend.PageHistory do
  @moduledoc """
  A page as it was at a point in its history (an update list entry's end), and restoring it
  (`Backend.Activities`).

  The page then is its current blocks with every block edited later put back to its value before
  that edit. Restoring writes the difference to now as one ordinary transaction, so
  others see it live, it's in the update list and it can be undone or restored itself.
  """

  import Ecto.Query

  alias Backend.{Activities, Blocks, PageWrites, Repo}
  alias Backend.Blocks.Block

  @page_types ~w(page database conversation agent)

  @doc """
  The page's blocks at `at`, in page order from the page block down to (not into) child pages, as
  `{block_id, content}`.
  """
  def page_at(%Block{} = page, %DateTime{} = at) do
    changes = Activities.changes_since(page.id, at)

    contents =
      page
      |> current_blocks(Map.keys(changes))
      |> Map.new(&{&1.id, Activities.content(&1)})
      |> Map.merge(changes)

    in_page_order(page.id, contents)
  end

  @doc """
  Turns the page back into how it was at `at`, as `user`. Returns `{:ok, :unchanged}` when
  nothing differs.
  """
  def restore(user, %Block{} = page, %DateTime{} = at) do
    PageWrites.submit(user, page.workspace_id, restore_operations(page, at), "page-history")
  end

  @doc "The operations that turn the page back into how it was at `at`."
  def restore_operations(%Block{} = page, %DateTime{} = at),
    do: PageWrites.operations(page.workspace_id, Activities.changes_since(page.id, at))

  # The page's blocks now, and the ones edited since that are no longer in it.
  defp current_blocks(page, edited_ids) do
    blocks = Blocks.list_page_subtree_changed(page.workspace_id, page.id)
    known = MapSet.new(blocks, & &1.id)
    missing = Enum.reject(edited_ids, &MapSet.member?(known, &1))

    blocks ++
      Repo.all(from b in Block, where: b.workspace_id == ^page.workspace_id and b.id in ^missing)
  end

  @doc """
  The alive blocks of `contents` (`%{block_id => content}`) in page order from `root_id` down to
  (not into) child pages, as `{block_id, content}`.
  """
  def in_page_order(root_id, contents), do: in_page_order(root_id, root_id, contents)

  defp in_page_order(root_id, id, contents) do
    case contents[id] do
      %{"alive" => true} = content ->
        children =
          if id != root_id and content["type"] in @page_types, do: [], else: content["children"]

        [{id, content} | Enum.flat_map(children || [], &in_page_order(root_id, &1, contents))]

      _gone ->
        []
    end
  end
end
