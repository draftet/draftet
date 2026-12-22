defmodule Backend.BranchesTest do
  use Backend.DataCase

  import Backend.TransactionFixtures
  import Ecto.Query

  alias Backend.{Blocks, Branches, Repo, Sidebar}
  alias Backend.Blocks.Block
  alias Backend.Branches.Branch
  alias Backend.PageMerge.Conflict

  setup do
    workspace = workspace_fixture!("Branch Workspace")
    owner = workspace_user_fixture!(workspace, %{account_type: "owner"})
    page = Blocks.create_root_page!(workspace, owner, "Plan")

    [a, b] =
      for text <- ["Alpha one", "Beta two"], do: create_block!(workspace, owner, page.id, text)

    %{workspace: workspace, owner: owner, page: page, a: a, b: b}
  end

  defp branch!(context), do: Branches.create!(context.owner, block(context.page.id), "Draft")
  defp block(id), do: Repo.get!(Block, id)
  defp text(id), do: block(id).text
  defp children(id), do: block(id).children
  defp copy(branch, id), do: branch.block_ids[id]

  describe "creating" do
    test "copies the page's blocks with new ids and fresh text", context do
      branch = branch!(context)
      copy_page = block(branch.branch_page_id)

      assert copy_page.parent_id == context.page.id
      assert copy_page.text == "Plan"
      assert copy_page.children == [copy(branch, context.a), copy(branch, context.b)]
      assert text(copy(branch, context.a)) == "Alpha one"
      assert block(copy(branch, context.a)).parent_id == copy_page.id
      assert branch.base[context.a]["text_spans"] == [%{"insert" => "Alpha one"}]
    end

    test "is a workspace event", context do
      branch = branch!(context)

      assert [event] =
               Backend.Repo.all(
                 from event in Backend.Events.Event,
                   where:
                     event.workspace_id == ^context.workspace.id and
                       event.type == "branch.created"
               )

      assert event.subject_id == branch.id
      assert event.actor_id == context.owner.id

      assert event.data == %{
               "pageId" => context.page.id,
               "branchPageId" => branch.branch_page_id,
               "kind" => "manual"
             }
    end

    test "the copy is hidden from the original", context do
      branch = branch!(context)

      assert children(context.page.id) == [context.a, context.b]

      ids =
        context.workspace.id
        |> Blocks.list_page_subtree_changed(context.page.id)
        |> Enum.map(& &1.id)

      refute branch.branch_page_id in ids

      Sidebar.record_page_opened!(
        context.workspace,
        context.owner,
        branch.branch_page_id,
        DateTime.utc_now()
      )

      %{recent: recent} = Sidebar.list_for_user(context.workspace, context.owner)
      refute Enum.any?(recent, &(&1.page_block_id == branch.branch_page_id))
    end

    test "child pages stay the original's and show in the copy", context do
      child = create_block!(context.workspace, context.owner, context.page.id, "Child", "page")
      branch = branch!(context)

      assert List.last(children(branch.branch_page_id)) == child
      assert block(child).parent_id == context.page.id

      ids =
        context.owner
        |> Blocks.list_authorized_page_subtree_changed(
          context.workspace.id,
          branch.branch_page_id
        )
        |> Enum.map(& &1.id)

      assert child in ids
    end
  end

  describe "previewing" do
    test "shows what a merge would change without changing anything", context do
      branch = branch!(context)

      submit!(context.workspace, context.owner, [
        text_update(copy(branch, context.a), "Alpha one more")
      ])

      added = create_block!(context.workspace, context.owner, branch.branch_page_id, "Gamma")

      submit!(
        context.workspace,
        context.owner,
        delete_block(branch.branch_page_id, copy(branch, context.b))
      )

      preview = Branches.preview(branch, :merge)

      assert preview.conflicts == []
      assert Enum.map(preview.blocks, &elem(&1, 0)) == [context.page.id, context.a, added]
      changes = Map.new(preview.changes, &{&1.block_id, &1})

      assert %{kind: :changed, before: %{"text_spans" => [%{"insert" => "Alpha one"}]}} =
               changes[context.a]

      assert changes[context.a].after["text_spans"] == [%{"insert" => "Alpha one more"}]
      assert %{kind: :created, before: nil} = changes[added]
      assert %{kind: :deleted, after_id: after_id} = changes[context.b]
      assert after_id == context.a
      assert List.last(preview.changes).block_id == context.b

      assert text(context.a) == "Alpha one"
      assert block(branch.branch_page_id).alive
    end

    test "shows conflicts and what resolving them would change", context do
      branch = branch!(context)

      submit!(context.workspace, context.owner, [
        text_update(copy(branch, context.a), "Alpha uno")
      ])

      submit!(context.workspace, context.owner, [text_update(context.a, "Alpha eins")])

      assert %{conflicts: [%Conflict{block_id: block_id}], changes: []} =
               Branches.preview(branch, :merge)

      assert block_id == context.a

      assert %{conflicts: [], changes: [%{block_id: ^block_id, kind: :changed}]} =
               Branches.preview(branch, :merge, %{{context.a, :text} => :branch})
    end

    test "an update shows the changes to the copy", context do
      branch = branch!(context)
      submit!(context.workspace, context.owner, [text_update(context.a, "Alpha from main")])

      assert %{changes: [%{block_id: block_id, kind: :changed} = change]} =
               Branches.preview(branch, :update)

      assert block_id == context.a
      assert change.before["text_spans"] == [%{"insert" => "Alpha one"}]
      assert text(copy(branch, context.a)) == "Alpha one"
    end
  end

  describe "merging" do
    test "brings the copy's changes into the original and archives the copy", context do
      branch = branch!(context)

      submit!(context.workspace, context.owner, [
        text_update(copy(branch, context.a), "Alpha one more")
      ])

      submit!(context.workspace, context.owner, [text_update(context.b, "Beta two edited")])

      assert {:ok, %{status: "merged"}} = Branches.merge(context.owner, branch)

      assert text(context.a) == "Alpha one more"
      assert text(context.b) == "Beta two edited"
      refute block(branch.branch_page_id).alive
    end

    test "blocks created and deleted in the copy", context do
      branch = branch!(context)
      added = create_block!(context.workspace, context.owner, branch.branch_page_id, "Gamma")

      submit!(
        context.workspace,
        context.owner,
        delete_block(branch.branch_page_id, copy(branch, context.b))
      )

      assert {:ok, _branch} = Branches.merge(context.owner, branch)

      assert children(context.page.id) == [context.a, added]
      assert block(added).parent_id == context.page.id
      assert text(added) == "Gamma"
      refute block(context.b).alive
    end

    test "a deleted block the original deleted too stays deleted", context do
      branch = branch!(context)
      submit!(context.workspace, context.owner, delete_block(context.page.id, context.b))

      assert {:ok, _branch} = Branches.merge(context.owner, branch)
      assert children(context.page.id) == [context.a]
    end

    test "conflicts leave everything unchanged until resolved", context do
      branch = branch!(context)

      submit!(context.workspace, context.owner, [
        text_update(copy(branch, context.a), "Alpha uno")
      ])

      submit!(context.workspace, context.owner, [text_update(context.a, "Alpha eins")])

      assert {:conflicts, [%Conflict{block_id: block_id, field: :text} = conflict], blocks} =
               Branches.merge(context.owner, branch)

      assert block_id == context.a
      assert conflict.main == [%{"insert" => "Alpha eins"}]
      assert conflict.branch == [%{"insert" => "Alpha uno"}]
      assert Enum.map(blocks, &elem(&1, 0)) == [context.page.id, context.a, context.b]
      assert text(context.a) == "Alpha eins"
      assert block(branch.branch_page_id).alive

      assert {:ok, _branch} =
               Branches.merge(context.owner, branch, %{{context.a, :text} => :branch})

      assert text(context.a) == "Alpha uno"
    end

    test "child pages moved in the copy stay where the original has them", context do
      child = create_block!(context.workspace, context.owner, context.page.id, "Child", "page")
      branch = branch!(context)
      submit!(context.workspace, context.owner, [list_remove(branch.branch_page_id, child)])

      assert {:ok, _branch} = Branches.merge(context.owner, branch)
      assert children(context.page.id) == [context.a, context.b, child]
    end

    test "refuses when a page changed since the preview", context do
      branch = branch!(context)
      submit!(context.workspace, context.owner, [text_update(copy(branch, context.a), "Alpha x")])
      %{version: version} = Branches.preview(branch, :merge)

      submit!(context.workspace, context.owner, [text_update(context.b, "Beta meanwhile")])

      assert {:error, :stale} = Branches.merge(context.owner, branch, %{}, version: version)
      assert text(context.a) == "Alpha one"
      assert block(branch.branch_page_id).alive

      %{version: version} = Branches.preview(branch, :merge)
      assert {:ok, _branch} = Branches.merge(context.owner, branch, %{}, version: version)
      assert text(context.a) == "Alpha x"
      assert text(context.b) == "Beta meanwhile"
    end

    test "edits to the copy also make a preview stale", context do
      branch = branch!(context)
      %{version: version} = Branches.preview(branch, :update)
      submit!(context.workspace, context.owner, [text_update(copy(branch, context.b), "Beta x")])

      assert {:error, :stale} =
               Branches.update_from_main(context.owner, branch, %{}, version: version)
    end

    test "needs edit rights on the original", context do
      branch = branch!(context)
      guest = workspace_user_fixture!(context.workspace, %{account_type: "guest"})

      assert {:error, {:forbidden, _requirement}} = Branches.merge(guest, branch)
    end

    test "only open branches", context do
      branch = branch!(context)
      {:ok, _branch} = Branches.close(context.owner, branch)

      assert {:error, :not_open} = Branches.merge(context.owner, branch)
      refute block(branch.branch_page_id).alive
    end
  end

  describe "merging offline edits" do
    defp content(id), do: Backend.Activities.content(block(id))
    defp with_text(content, text), do: %{content | "text_spans" => [%{"insert" => text}]}

    defp offline!(context, base, result, id \\ Ecto.UUID.generate()) do
      Branches.merge_offline(context.owner, block(context.page.id), base, result, id, "Offline")
    end

    test "edits that don't overlap are written into the page", context do
      base = %{context.a => content(context.a)}
      result = %{context.a => with_text(content(context.a), "Alpha one offline")}
      submit!(context.workspace, context.owner, [text_update(context.b, "Beta online")])

      assert {:ok, :merged} = offline!(context, base, result)
      assert text(context.a) == "Alpha one offline"
      assert text(context.b) == "Beta online"
      assert Branches.list_open(context.page.id) == []
    end

    test "blocks created offline are added", context do
      new = Ecto.UUID.generate()
      page = content(context.page.id)
      base = %{context.page.id => page}

      result = %{
        context.page.id => %{page | "children" => [context.a, new, context.b]},
        new => %{
          "type" => "text",
          "alive" => true,
          "parent_id" => context.page.id,
          "children" => [],
          "properties" => %{},
          "text_spans" => [%{"insert" => "Gamma"}]
        }
      }

      assert {:ok, :merged} = offline!(context, base, result)
      assert children(context.page.id) == [context.a, new, context.b]
      assert text(new) == "Gamma"
    end

    test "overlapping edits leave the page and become an offline branch", context do
      base = %{context.a => content(context.a), context.b => content(context.b)}

      result = %{
        context.a => with_text(content(context.a), "Alpha uno"),
        context.b => with_text(content(context.b), "Beta offline")
      }

      submit!(context.workspace, context.owner, [text_update(context.a, "Alpha eins")])

      assert {:ok, %Branch{kind: "offline", name: "Offline"} = branch} =
               offline!(context, base, result)

      assert text(context.a) == "Alpha eins"
      assert text(context.b) == "Beta two"
      assert text(copy(branch, context.a)) == "Alpha uno"
      assert text(copy(branch, context.b)) == "Beta offline"

      assert {:conflicts, [%{block_id: block_id}], _blocks} =
               Branches.merge(context.owner, branch)

      assert block_id == context.a

      assert {:ok, _branch} =
               Branches.merge(context.owner, branch, %{{context.a, :text} => :branch})

      assert text(context.a) == "Alpha uno"
      assert text(context.b) == "Beta offline"
    end

    test "a retry gets the first answer", context do
      base = %{context.a => content(context.a)}
      result = %{context.a => with_text(content(context.a), "Alpha uno")}
      submit!(context.workspace, context.owner, [text_update(context.a, "Alpha eins")])
      id = Ecto.UUID.generate()

      assert {:ok, %Branch{id: branch_id}} = offline!(context, base, result, id)
      assert {:ok, %Branch{id: ^branch_id}} = offline!(context, base, result, id)
      assert length(Branches.list_open(context.page.id)) == 1

      merged = %{context.b => with_text(content(context.b), "Beta x")}
      id = Ecto.UUID.generate()
      assert {:ok, :merged} = offline!(context, %{context.b => content(context.b)}, merged, id)
      submit!(context.workspace, context.owner, [text_update(context.b, "Beta y")])
      assert {:ok, :merged} = offline!(context, %{context.b => content(context.b)}, merged, id)
      assert text(context.b) == "Beta y"
    end

    test "child pages created offline go into the page even with conflicts", context do
      child = Ecto.UUID.generate()
      page = content(context.page.id)

      base = %{context.page.id => page, context.a => content(context.a)}

      result = %{
        context.page.id => %{page | "children" => [context.a, child, context.b]},
        context.a => with_text(content(context.a), "Alpha uno"),
        child => %{
          "type" => "page",
          "alive" => true,
          "parent_id" => context.page.id,
          "children" => [],
          "properties" => %{},
          "text_spans" => [%{"insert" => "Notes"}]
        }
      }

      submit!(context.workspace, context.owner, [text_update(context.a, "Alpha eins")])

      assert {:ok, %Branch{}} = offline!(context, base, result)
      assert children(context.page.id) == [context.a, child, context.b]
      assert text(child) == "Notes"
    end

    test "blocks of other pages are refused", context do
      other = Blocks.create_root_page!(context.workspace, context.owner, "Other")
      elsewhere = create_block!(context.workspace, context.owner, other.id, "Elsewhere")
      result = %{elsewhere => with_text(content(elsewhere), "Changed")}

      assert {:error, :outside_page} =
               offline!(context, %{elsewhere => content(elsewhere)}, result)

      assert text(elsewhere) == "Elsewhere"
    end
  end

  describe "updating from main" do
    test "brings the original's changes into the copy, and later merges keep them", context do
      branch = branch!(context)
      submit!(context.workspace, context.owner, [text_update(context.a, "Alpha one from main")])
      added = create_block!(context.workspace, context.owner, context.page.id, "Delta")

      submit!(context.workspace, context.owner, [
        text_update(copy(branch, context.b), "Beta in branch")
      ])

      assert {:ok, branch} = Branches.update_from_main(context.owner, branch)

      assert text(copy(branch, context.a)) == "Alpha one from main"
      copied = copy(branch, added)
      assert copied && copied != added

      assert children(branch.branch_page_id) == [
               copy(branch, context.a),
               copy(branch, context.b),
               copied
             ]

      assert text(copied) == "Delta"
      assert branch.base[context.a]["text_spans"] == [%{"insert" => "Alpha one from main"}]

      # Edited again on main; the branch's older copy of it isn't a change to bring back.
      submit!(context.workspace, context.owner, [text_update(added, "Delta later")])
      assert {:ok, _branch} = Branches.merge(context.owner, branch)

      assert text(added) == "Delta later"
      assert text(context.b) == "Beta in branch"
      assert children(context.page.id) == [context.a, context.b, added]
    end

    test "conflicts are named from the original's side", context do
      branch = branch!(context)

      submit!(context.workspace, context.owner, [
        text_update(copy(branch, context.a), "Alpha uno")
      ])

      submit!(context.workspace, context.owner, [text_update(context.a, "Alpha eins")])

      assert {:conflicts, [conflict], _blocks} = Branches.update_from_main(context.owner, branch)
      assert conflict.main == [%{"insert" => "Alpha eins"}]
      assert conflict.branch == [%{"insert" => "Alpha uno"}]

      assert {:ok, _branch} =
               Branches.update_from_main(context.owner, branch, %{{context.a, :text} => :main})

      assert text(copy(branch, context.a)) == "Alpha eins"
    end
  end

  describe "offline merge recovery for deleted or pageless rows" do
    test "recovers offline edits to a deleted row into a standalone private page idempotently",
         context do
      table =
        Backend.Blocks.create_child!(
          Backend.Repo.get!(Backend.Blocks.Block, context.page.id),
          context.owner,
          %{type: :table, text: "Items"}
        )

      Backend.Tables.ensure_required_fields!(context.workspace.id, context.owner.id, table.id)

      row =
        Backend.Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
          "tableId" => table.id
        })

      Backend.Tables.delete_row!(context.workspace.id, context.owner.id, row.id, %{
        "tableId" => table.id
      })

      child_id = Ecto.UUID.generate()
      client_merge_id = Ecto.UUID.generate()

      payload = %{
        "pageId" => row.id,
        "clientMergeId" => client_merge_id,
        "name" => "Offline changes",
        "base" => %{},
        "result" => %{
          row.id => %{
            "type" => "page",
            "alive" => true,
            "parentId" => table.id,
            "children" => [child_id],
            "properties" => %{},
            "textSpans" => [%{"insert" => "My row draft"}]
          },
          child_id => %{
            "type" => "text",
            "alive" => true,
            "parentId" => row.id,
            "children" => [],
            "properties" => %{},
            "textSpans" => [%{"insert" => "Important offline notes"}]
          }
        }
      }

      token = Backend.Accounts.generate_workspace_session(context.owner)

      assert {:ok, %{status: "recovered", reason: "row_deleted", pageId: recovered_id, title: title}} =
               BackendWeb.EditingRequests.run("page:offline_merge", payload, token)

      assert title == "Recovered: My row draft"
      recovered_page = Backend.Repo.get!(Backend.Blocks.Block, recovered_id)
      assert recovered_page.alive == true
      assert length(recovered_page.children) == 1
      recovered_child = Backend.Repo.get!(Backend.Blocks.Block, hd(recovered_page.children))
      assert recovered_child.text == "Important offline notes"

      # Retrying the same clientMergeId is idempotent and returns the same recovery page.
      assert {:ok, %{status: "recovered", reason: "row_deleted", pageId: ^recovered_id}} =
               BackendWeb.EditingRequests.run("page:offline_merge", payload, token)
    end

    test "recovers offline edits when a row was moved to a table with pages turned off",
         context do
      source =
        Backend.Blocks.create_child!(
          Backend.Repo.get!(Backend.Blocks.Block, context.page.id),
          context.owner,
          %{type: :table, text: "With pages"}
        )

      target =
        Backend.Blocks.create_child!(
          Backend.Repo.get!(Backend.Blocks.Block, context.page.id),
          context.owner,
          %{type: :table, text: "No pages", properties: %{"pagesEnabled" => false}}
        )

      Backend.Tables.ensure_required_fields!(context.workspace.id, context.owner.id, source.id)
      Backend.Tables.ensure_required_fields!(context.workspace.id, context.owner.id, target.id)

      row =
        Backend.Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
          "tableId" => source.id
        })

      Backend.Tables.move_row!(context.workspace.id, context.owner.id, row.id, %{
        "sourceTableId" => source.id,
        "targetTableId" => target.id
      })

      payload = %{
        "pageId" => row.id,
        "clientMergeId" => Ecto.UUID.generate(),
        "name" => "Offline changes",
        "base" => %{},
        "result" => %{
          row.id => %{
            "type" => "page",
            "alive" => true,
            "parentId" => source.id,
            "children" => [],
            "properties" => %{},
            "textSpans" => [%{"insert" => "Moved row"}]
          }
        }
      }

      token = Backend.Accounts.generate_workspace_session(context.owner)

      assert {:ok, %{status: "recovered", reason: "row_pages_disabled", pageId: recovered_id}} =
               BackendWeb.EditingRequests.run("page:offline_merge", payload, token)

      assert Backend.Repo.get!(Backend.Blocks.Block, recovered_id).text == "Recovered: Moved row"
    end
  end
end
