defmodule Backend.PageHistoryTest do
  use Backend.DataCase

  import Backend.TransactionFixtures

  alias Backend.{Activities, Blocks, PageHistory, Repo}
  alias Backend.Activities.Edit
  alias Backend.Blocks.Block

  setup do
    workspace = workspace_fixture!("History Workspace")
    owner = workspace_user_fixture!(workspace, %{account_type: "owner"})
    root = Blocks.create_root_page!(workspace, owner, "Root")
    %{workspace: workspace, owner: owner, root: root}
  end

  # The first version: three blocks, then a pause so later edits start new entries.
  defp first_version(%{workspace: workspace, owner: owner, root: root}) do
    ids =
      for text <- ["Alpha", "Beta", "Gamma"], do: create_block!(workspace, owner, root.id, text)

    age_edits!(11 * 60)
    {[entry], false} = Activities.list(root.id)
    {ids, entry.ended_at}
  end

  defp later_changes(%{workspace: workspace, owner: owner, root: root}, [alpha, beta, gamma]) do
    submit!(workspace, owner, [text_update(alpha, "Alpha edited")])
    submit!(workspace, owner, [update_block(beta, %{"type" => "heading_1"})])
    submit!(workspace, owner, delete_block(root.id, gamma))
    added = create_block!(workspace, owner, root.id, "Added later")
    submit!(workspace, owner, [list_after(root.id, alpha)])
    added
  end

  test "the page at the end of an entry", context do
    {[alpha, beta, gamma] = ids, first} = first_version(context)
    added = later_changes(context, ids)

    blocks = PageHistory.page_at(page(context), first)

    assert Enum.map(blocks, &elem(&1, 0)) == [context.root.id, alpha, beta, gamma]
    refute added in Enum.map(blocks, &elem(&1, 0))

    contents = Map.new(blocks)
    assert contents[alpha]["text_spans"] == [%{"insert" => "Alpha"}]
    assert contents[beta]["type"] == "text"
    assert contents[gamma]["alive"]
  end

  test "restoring an entry brings the page back as it was, as a new entry", context do
    {ids, first} = first_version(context)
    expected = PageHistory.page_at(page(context), first)
    later_changes(context, ids)

    assert {:ok, %{}} = PageHistory.restore(context.owner, page(context), first)

    assert current(context) == expected
    assert {[restore_entry | _], _} = Activities.list(context.root.id)
    assert restore_entry.actor.id == context.owner.id
  end

  test "restoring brings back formatting by changing only what differs", context do
    block_id = create_block!(context.workspace, context.owner, context.root.id, "Plain")

    bold = [%{"insert" => "Bold", "attributes" => %{"bold" => true}}, %{"insert" => " text"}]
    submit!(context.workspace, context.owner, [spans_update(block_id, bold)])
    age_edits!(11 * 60)
    {[bold_entry | _], _} = Activities.list(context.root.id)

    submit!(context.workspace, context.owner, [text_update(block_id, "Plain again")])
    {:ok, _} = PageHistory.restore(context.owner, page(context), bold_entry.ended_at)

    assert Repo.get!(Block, block_id).text_spans == bold
  end

  test "restoring the latest entry changes nothing", context do
    {_ids, first} = first_version(context)
    assert {:ok, :unchanged} = PageHistory.restore(context.owner, page(context), first)
  end

  test "restoring needs edit rights", context do
    {ids, first} = first_version(context)
    later_changes(context, ids)
    viewer = workspace_user_fixture!(context.workspace, %{account_type: "guest"})

    assert {:error, {:forbidden, _requirement}} =
             PageHistory.restore(viewer, page(context), first)
  end

  defp page(context), do: Repo.get!(Block, context.root.id)

  # The page as it is now, in the same form as `page_at/2`.
  defp current(context) do
    contents =
      Blocks.list_page_subtree_changed(context.workspace.id, context.root.id)
      |> Map.new(&{&1.id, Activities.content(&1)})

    in_order(context.root.id, contents)
  end

  defp in_order(id, contents) do
    case contents[id] do
      %{"alive" => true} = content ->
        [{id, content} | Enum.flat_map(content["children"], &in_order(&1, contents))]

      _gone ->
        []
    end
  end

  defp age_edits!(seconds) do
    time = DateTime.add(DateTime.utc_now(), -seconds, :second)
    Repo.update_all(Edit, set: [started_at: time, changed_at: time])
  end
end
