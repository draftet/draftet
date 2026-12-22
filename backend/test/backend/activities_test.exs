defmodule Backend.ActivitiesTest do
  use Backend.DataCase

  import Backend.TransactionFixtures, except: [create_block!: 4, create_block!: 5, submit!: 3]

  alias Backend.{Activities, Blocks, Repo, TransactionFixtures}
  alias Backend.Activities.{Edit, Entry}
  alias Backend.Operations.Transaction
  alias Backend.Workspaces.Workspace

  setup do
    workspace = workspace_fixture!("Activity Workspace")
    owner = workspace_user_fixture!(workspace, %{account_type: "owner"})
    root = Blocks.create_root_page!(workspace, owner, "Root")
    %{workspace: workspace, owner: owner, root: root}
  end

  test "an author's edits in a stretch are one row per block and one entry", context do
    block_id = create_block!(context, "Hello")
    submit!(context, [text_update(block_id, "Hello w")])
    submit!(context, [text_update(block_id, "Hello world")])

    # One row for the block, one for the page's children.
    assert Repo.aggregate(Edit, :count) == 2
    assert {[%Entry{} = entry], false} = Activities.list(context.root.id)
    assert entry.actor.id == context.owner.id

    edits = Map.new(entry.edits, &{&1.block_id, &1})
    assert %{kind: "created", value_before: nil, value_after: after_value} = edits[block_id]
    assert after_value["text_spans"] == [%{"insert" => "Hello world"}]

    assert %{
             kind: "changed",
             value_before: %{"children" => []},
             value_after: %{"children" => [^block_id]}
           } = edits[context.root.id]
  end

  test "a row keeps its value before while later changes move its value after", context do
    block_id = create_block!(context, "Monday")
    age_edits!(11 * 60)

    submit!(context, [text_update(block_id, "Tuesday")])
    submit!(context, [text_update(block_id, "Friday")])

    {[newest, _created], false} = Activities.list(context.root.id)
    assert [%{kind: "changed", value_before: old, value_after: new}] = newest.edits
    assert text(old) == "Monday"
    assert text(new) == "Friday"
  end

  test "a pause of 10 minutes or another author starts a new entry", context do
    block_id = create_block!(context, "One")
    age_edits!(11 * 60)
    submit!(context, [text_update(block_id, "Two")])

    other = workspace_user_fixture!(context.workspace, %{account_type: "owner"})
    submit!(%{context | owner: other}, [text_update(block_id, "Three")])

    assert {[third, second, first], false} = Activities.list(context.root.id)

    assert {third.actor.id, second.actor.id, first.actor.id} ==
             {other.id, context.owner.id, context.owner.id}
  end

  test "another author's change in between starts a new row, so it stays its own step", context do
    block_id = create_block!(context, "One")
    other = workspace_user_fixture!(context.workspace, %{account_type: "owner"})
    submit!(%{context | owner: other}, [text_update(block_id, "Two")])
    submit!(context, [text_update(block_id, "Three")])

    texts =
      Repo.all(from e in Edit, where: e.block_id == ^block_id, order_by: e.started_at)
      |> Enum.map(&{text(&1.value_before), text(&1.value_after)})

    assert texts == [{nil, "One"}, {"One", "Two"}, {"Two", "Three"}]
  end

  test "deleted blocks are recorded; created and deleted again leaves nothing", context do
    kept = create_block!(context, "Kept")
    age_edits!(11 * 60)

    submit!(context, delete_block(context.root.id, kept))
    passing = create_block!(context, "Passing")
    submit!(context, delete_block(context.root.id, passing))

    {[newest, _created], false} = Activities.list(context.root.id)
    edits = Map.new(newest.edits, &{&1.block_id, &1})

    assert %{kind: "deleted", value_before: %{"alive" => true}, value_after: %{"alive" => false}} =
             edits[kept]

    refute Map.has_key?(edits, passing)
  end

  test "a change undone within its stretch leaves no row", context do
    block_id = create_block!(context, "Same")
    age_edits!(11 * 60)

    submit!(context, [text_update(block_id, "Other")])
    submit!(context, [text_update(block_id, "Same")])

    assert {[_created], false} = Activities.list(context.root.id)
  end

  test "a block moved to another page is recorded on both", context do
    page_id = Ecto.UUID.generate()

    submit!(context, [
      %{
        "command" => "set",
        "pointer" => pointer(page_id),
        "args" => %{"id" => page_id, "type" => "page", "parent_id" => context.root.id}
      },
      list_after(context.root.id, page_id)
    ])

    block_id = create_block!(context, "Moving")
    age_edits!(11 * 60)
    submit!(context, [list_after(page_id, block_id)])

    assert {[%{edits: root_edits} | _], _} = Activities.list(context.root.id)
    assert {[%{edits: page_edits} | _], _} = Activities.list(page_id)
    assert block_id in Enum.map(root_edits, & &1.block_id)
    assert block_id in Enum.map(page_edits, & &1.block_id)
  end

  test "the page at a point comes from the later edits' values before", context do
    block_id = create_block!(context, "First")
    age_edits!(11 * 60)
    {[first_entry], false} = Activities.list(context.root.id)

    submit!(context, [text_update(block_id, "Second")])
    added = create_block!(context, "Added later")

    changes = Activities.changes_since(context.root.id, first_entry.ended_at)

    assert text(changes[block_id]) == "First"
    assert Map.fetch!(changes, added) == nil
    assert changes[context.root.id]["children"] == [block_id]
  end

  test "an entry is found by its id, and ends at its newest row's change", context do
    create_block!(context, "One")
    {[entry], false} = Activities.list(context.root.id)

    assert Activities.entry_end(context.root.id, entry.id) == entry.ended_at
    assert Activities.entry_end(context.root.id, Ecto.UUID.generate()) == nil
  end

  test "commits remove edits older than the history window", context do
    create_block!(context, "Old")
    age_edits!(31 * 24 * 60 * 60)

    create_block!(context, "New")

    assert {[_new], false} = Activities.list(context.root.id)
  end

  test "the history window is the workspace's setting", context do
    Repo.update!(
      Ecto.Changeset.change(Repo.get!(Workspace, context.workspace.id),
        history_settings: %{"history_window_days" => 2}
      )
    )

    create_block!(context, "Old")
    age_edits!(3 * 24 * 60 * 60)
    create_block!(context, "New")

    assert {[_new], false} = Activities.list(context.root.id)
  end

  test "commits remove transactions older than the log retention", context do
    old =
      Repo.insert!(%Transaction{
        workspace_id: context.workspace.id,
        request_id: Ecto.UUID.generate(),
        inserted_at: DateTime.add(DateTime.utc_now(), -8, :day)
      })

    create_block!(context, "New")

    refute Repo.get(Transaction, old.id)
  end

  defp text(nil), do: nil
  defp text(content), do: Activities.plain_text(content["text_spans"])

  defp create_block!(context, text),
    do: TransactionFixtures.create_block!(context.workspace, context.owner, context.root.id, text)

  defp submit!(context, operations),
    do: TransactionFixtures.submit!(context.workspace, context.owner, operations)

  # As if every edit so far had happened `seconds` earlier.
  defp age_edits!(seconds) do
    time = DateTime.add(DateTime.utc_now(), -seconds, :second)
    Repo.update_all(Edit, set: [started_at: time, changed_at: time])
  end
end
