defmodule Backend.TasksTest do
  use Backend.DataCase

  alias Backend.Blocks
  alias Backend.Blocks.Block
  alias Backend.Repo
  alias Backend.Tables
  alias Backend.Tables.Field
  alias Backend.Tasks

  setup do
    workspace = workspace_fixture!("Tasks Workspace")

    user =
      workspace_user_fixture!(workspace, %{
        email: "tasks-#{System.unique_integer([:positive])}@example.local",
        name: "Tasks User",
        account_type: "owner"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Tasks"})
    Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    status = create_field!(workspace, user, table, "Status", "status", "a1", %{})
    assignee = create_field!(workspace, user, table, "Assignee", "person", "a2", %{})
    due = create_field!(workspace, user, table, "Due", "datetime", "a3", %{})

    source =
      Tasks.create_source!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "statusFieldId" => status.id,
        "assigneeFieldId" => assignee.id,
        "dueDateFieldId" => due.id
      })

    %{
      user: user,
      workspace: workspace,
      table: table,
      status: Repo.preload(status, :options),
      assignee: assignee,
      due: due,
      source: source
    }
  end

  test "serializes mapped row pages and applies task filters", context do
    first = create_row!(context, "Write tests")
    second = create_row!(context, "Ship feature")

    Tables.set_cell!(context.workspace.id, context.user.id, %{
      "tableId" => context.table.id,
      "rowId" => first.id,
      "fieldId" => context.assignee.id,
      "value" => [context.user.id]
    })

    Tables.set_cell!(context.workspace.id, context.user.id, %{
      "tableId" => context.table.id,
      "rowId" => second.id,
      "fieldId" => context.due.id,
      "value" =>
        Date.utc_today()
        |> Date.add(-1)
        |> DateTime.new!(~T[00:00:00], "Etc/UTC")
        |> DateTime.to_unix(:millisecond)
    })

    all = Tasks.serialize_workspace(context.workspace.id, context.user.id)
    assert Enum.sort(Enum.map(all.tasks, & &1.title)) == ["Ship feature", "Write tests"]

    assert Enum.find(all.tasks, &(&1.id == first.id)).assignees == [
             %{id: context.user.id, name: context.user.name, avatar: context.user.avatar}
           ]

    assigned =
      Tasks.serialize_workspace(context.workspace.id, context.user.id, %{
        "filter" => "assigned_to_me"
      })

    assert Enum.map(assigned.tasks, & &1.id) == [first.id]

    unassigned =
      Tasks.serialize_workspace(context.workspace.id, context.user.id, %{"filter" => "unassigned"})

    assert Enum.map(unassigned.tasks, & &1.id) == [second.id]

    overdue =
      Tasks.serialize_workspace(context.workspace.id, context.user.id, %{"filter" => "overdue"})

    assert Enum.map(overdue.tasks, & &1.id) == [second.id]

    complete = Enum.find(context.status.options, &(&1.group == "complete"))

    Tables.set_cell!(context.workspace.id, context.user.id, %{
      "tableId" => context.table.id,
      "rowId" => second.id,
      "fieldId" => context.status.id,
      "value" => complete.id
    })

    completed =
      Tasks.serialize_workspace(context.workspace.id, context.user.id, %{"filter" => "completed"})

    assert Enum.map(completed.tasks, & &1.id) == [second.id]

    assert Tasks.serialize_workspace(context.workspace.id, context.user.id, %{
             "filter" => "overdue"
           }).tasks == []
  end

  test "search and cursor pagination are stable", context do
    first = create_row!(context, "Alpha task")
    _second = create_row!(context, "Beta task")

    search =
      Tasks.serialize_workspace(context.workspace.id, context.user.id, %{"search" => "alpha"})

    assert Enum.map(search.tasks, & &1.id) == [first.id]

    page = Tasks.serialize_workspace(context.workspace.id, context.user.id, %{"limit" => "1"})
    assert length(page.tasks) == 1
    assert is_binary(page.nextCursor)

    next =
      Tasks.serialize_workspace(context.workspace.id, context.user.id, %{
        "limit" => "1",
        "cursor" => page.nextCursor
      })

    assert length(next.tasks) == 1
    refute hd(page.tasks).id == hd(next.tasks).id
  end

  test "task sources are visible to all accessible users and filtered per view", context do
    other_user =
      workspace_user_fixture!(context.workspace, %{
        email: "other-tasks-#{System.unique_integer([:positive])}@example.local",
        name: "Other Tasks User"
      })

    second_table =
      Blocks.create_child!(Repo.get!(Block, context.table.parent_id), context.user, %{
        type: :table,
        text: "Ops Tasks"
      })

    second_title = Tables.ensure_required_fields!(context.workspace.id, context.user.id, second_table.id)
    second_status = create_field!(context.workspace, context.user, second_table, "Status", "status", "a1", %{})
    second_assignee = create_field!(context.workspace, context.user, second_table, "Assignee", "person", "a2", %{})

    second_source =
      Tasks.create_source!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => second_table.id,
        "statusFieldId" => second_status.id,
        "assigneeFieldId" => second_assignee.id
      })

    first_row = create_row!(context, "Primary task")

    second_row =
      Tables.create_row!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => second_table.id
      })

    Tables.set_cell!(context.workspace.id, context.user.id, %{
      "tableId" => second_table.id,
      "rowId" => second_row.id,
      "fieldId" => second_title.id,
      "value" => "Ops task"
    })

    # Both users see all accessible task tables by default (no global opt-in required)
    other_all = Tasks.serialize_workspace(context.workspace.id, other_user.id)
    assert MapSet.new(Enum.map(other_all.sources, & &1.id)) == MapSet.new([context.source.id, second_source.id])
    assert MapSet.new(Enum.map(other_all.tasks, & &1.id)) == MapSet.new([first_row.id, second_row.id])

    # A custom view scoped to second_source only returns Ops tasks
    {:ok, ops_view} =
      Tasks.create_view(context.workspace.id, other_user.id, %{
        "name" => "Ops only",
        "layout" => "list",
        "config" => %{"sourceIds" => [second_source.id]}
      })

    ops_payload =
      Tasks.serialize_workspace(context.workspace.id, other_user.id, %{"viewId" => ops_view.id})

    assert Enum.map(ops_payload.tasks, & &1.id) == [second_row.id]
    assert length(ops_payload.sources) == 2
  end

  test "rejects fields from another table and protects mapped fields", context do
    other =
      Blocks.create_child!(Repo.get!(Block, context.table.parent_id), context.user, %{
        type: :table,
        text: "Other"
      })

    Tables.ensure_required_fields!(context.workspace.id, context.user.id, other.id)

    other_person =
      create_field!(context.workspace, context.user, other, "Owner", "person", "a1", %{})

    assert_raise Ecto.NoResultsError, fn ->
      Tasks.create_source!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => context.table.id,
        "statusFieldId" => context.status.id,
        "assigneeFieldId" => other_person.id
      })
    end

    assert_raise ArgumentError, "field is used by a task source", fn ->
      Tables.delete_field!(context.workspace.id, context.user.id, context.assignee.id, %{
        "tableId" => context.table.id
      })
    end

    assert Repo.get!(Field, context.assignee.id).alive
  end

  test "task source operations dispatch through the transaction operation layer", context do
    Tasks.delete_source!(context.workspace.id, context.user.id, context.source.id)
    source_id = Ecto.UUID.generate()

    Backend.Operations.Apply.apply!(context.workspace.id, context.user.id, %{
      "command" => "createTaskSource",
      "pointer" => %{"table" => "task_source", "id" => source_id},
      "path" => [],
      "args" => %{
        "tableId" => context.table.id,
        "statusFieldId" => context.status.id,
        "assigneeFieldId" => context.assignee.id,
        "dueDateFieldId" => context.due.id
      }
    })

    assert Enum.map(
             Tasks.serialize_workspace(context.workspace.id, context.user.id).sources,
             & &1.id
           ) == [source_id]

    Backend.Operations.Apply.apply!(context.workspace.id, context.user.id, %{
      "command" => "deleteTaskSource",
      "pointer" => %{"table" => "task_source", "id" => source_id},
      "path" => [],
      "args" => %{}
    })

    assert Tasks.serialize_workspace(context.workspace.id, context.user.id).sources == []
  end

  describe "multi-level sub-tasks" do
    setup context do
      subtasks_field =
        create_field!(context.workspace, context.user, context.table, "Sub-tasks", "relation", "a4", %{
          "targetTableId" => context.table.id,
          "cardinality" => "many"
        })

      parent_field =
        create_field!(context.workspace, context.user, context.table, "Parent task", "relation", "a5", %{
          "targetTableId" => context.table.id,
          "cardinality" => "one",
          "twoWayFieldId" => subtasks_field.id
        })

      source =
        Tasks.update_source!(context.workspace.id, context.user.id, context.source.id, %{
          "parentFieldId" => parent_field.id
        })

      Map.merge(context, %{
        subtasks_field: subtasks_field,
        parent_field: parent_field,
        source: source
      })
    end

    test "serializes top-level tasks with recursive progress and expands multi-level sub-tasks",
         context do
      root = create_row!(context, "Launch v1")
      child = create_row!(context, "Backend API")
      grandchild = create_row!(context, "Write migration")
      sibling_child = create_row!(context, "Frontend UI")

      link_parent!(context, child, root)
      link_parent!(context, grandchild, child)
      link_parent!(context, sibling_child, root)

      complete = Enum.find(context.status.options, &(&1.group == "complete"))

      # Complete grandchild and sibling_child; root and child stay incomplete (independent status)
      Tables.set_cell!(context.workspace.id, context.user.id, %{
        "tableId" => context.table.id,
        "rowId" => grandchild.id,
        "fieldId" => context.status.id,
        "value" => complete.id
      })

      Tables.set_cell!(context.workspace.id, context.user.id, %{
        "tableId" => context.table.id,
        "rowId" => sibling_child.id,
        "fieldId" => context.status.id,
        "value" => complete.id
      })

      # All filter shows only top-level tasks with recursive descendant counts (2 of 3 complete)
      all = Tasks.serialize_workspace(context.workspace.id, context.user.id)
      assert Enum.map(all.tasks, & &1.id) == [root.id]
      [root_task] = all.tasks
      assert root_task.subtaskCount == 3
      assert root_task.completedSubtaskCount == 2
      assert root_task.directSubtaskCount == 2
      assert root_task.status.group != "complete"

      # Source metadata includes titleFieldId, parentField, and subtasksFieldId
      [src] = all.sources
      assert src.parentField.id == context.parent_field.id
      assert src.subtasksFieldId == context.subtasks_field.id
      assert is_binary(src.titleFieldId)

      # Expanding root returns direct children with their own nested counts
      {:ok, root_sub} = Tasks.list_subtasks(context.workspace.id, context.user.id, root.id)
      assert root_sub.ancestors == []
      assert root_sub.progress == %{total: 3, completed: 2}
      assert Enum.map(root_sub.subtasks, & &1.id) == [child.id, sibling_child.id]

      child_item = Enum.find(root_sub.subtasks, &(&1.id == child.id))
      assert child_item.subtaskCount == 1
      assert child_item.completedSubtaskCount == 1
      assert child_item.directSubtaskCount == 1
      assert child_item.parentId == root.id
      assert child_item.parentTitle == "Launch v1"

      # Expanding child returns grandchild and ancestor breadcrumb [Launch v1]
      {:ok, child_sub} = Tasks.list_subtasks(context.workspace.id, context.user.id, child.id)
      assert child_sub.ancestors == [%{id: root.id, title: "Launch v1"}]
      assert child_sub.progress == %{total: 1, completed: 1}
      assert Enum.map(child_sub.subtasks, & &1.id) == [grandchild.id]

      # Grandchild has full ancestor chain [Launch v1, Backend API]
      {:ok, grand_sub} = Tasks.list_subtasks(context.workspace.id, context.user.id, grandchild.id)

      assert grand_sub.ancestors == [
               %{id: root.id, title: "Launch v1"},
               %{id: child.id, title: "Backend API"}
             ]

      # Assigned-to-me and search include matching sub-tasks directly with parentTitle breadcrumb
      Tables.set_cell!(context.workspace.id, context.user.id, %{
        "tableId" => context.table.id,
        "rowId" => grandchild.id,
        "fieldId" => context.assignee.id,
        "value" => [context.user.id]
      })

      assigned =
        Tasks.serialize_workspace(context.workspace.id, context.user.id, %{
          "filter" => "assigned_to_me"
        })

      assert [assigned_grand] = assigned.tasks
      assert assigned_grand.id == grandchild.id
      assert assigned_grand.parentId == child.id
      assert assigned_grand.parentTitle == "Backend API"

      searched =
        Tasks.serialize_workspace(context.workspace.id, context.user.id, %{"search" => "migration"})

      assert [found] = searched.tasks
      assert found.id == grandchild.id
      assert found.parentTitle == "Backend API"

      # Row properties include taskSource with parentField so row pages render sub-tasks
      props = Tables.serialize_row_properties(context.workspace.id, root.id, context.user)
      assert props.taskSource.parentField.id == context.parent_field.id
    end

    test "prevents self-parenting, cycles from either relation side, and excessive depth",
         context do
      a = create_row!(context, "Task A")
      b = create_row!(context, "Task B")
      c = create_row!(context, "Task C")

      # Self-parenting rejected
      assert_raise ArgumentError, "a task cannot be its own parent", fn ->
        link_parent!(context, a, a)
      end

      link_parent!(context, b, a)
      link_parent!(context, c, b)

      # Direct / multi-hop cycle via parent field rejected
      assert_raise ArgumentError, "cannot create a circular parent-child task relationship", fn ->
        link_parent!(context, a, c)
      end

      # Cycle via inverse "Sub-tasks" field is also rejected
      assert_raise ArgumentError, "cannot create a circular parent-child task relationship", fn ->
        Tables.add_relation!(context.workspace.id, context.user.id, %{
          "tableId" => context.table.id,
          "rowId" => c.id,
          "fieldId" => context.subtasks_field.id,
          "targetRowId" => a.id
        })
      end

      # Max depth (8 levels) enforced
      chain =
        Enum.reduce(1..Tasks.max_hierarchy_depth(), [a], fn idx, [parent | _] = acc ->
          next = create_row!(context, "Level #{idx}")
          if idx == 1, do: acc, else: (link_parent!(context, next, parent); [next | acc])
        end)

      # Ensure we build a clean chain up to max depth from a fresh root
      fresh_root = create_row!(context, "Fresh Root")

      deepest =
        Enum.reduce(1..Tasks.max_hierarchy_depth(), fresh_root, fn idx, parent ->
          node = create_row!(context, "Depth #{idx}")
          link_parent!(context, node, parent)
          node
        end)

      too_deep = create_row!(context, "Too Deep")

      assert_raise ArgumentError, ~r/at most/, fn ->
        link_parent!(context, too_deep, deepest)
      end

      assert length(chain) > 0
    end

    test "protects parent_field_id from deletion and invalid reconfiguration", context do
      assert_raise ArgumentError, "field is used by a task source", fn ->
        Tables.delete_field!(context.workspace.id, context.user.id, context.parent_field.id, %{
          "tableId" => context.table.id
        })
      end

      assert_raise ArgumentError, "field is used as a task parent relation", fn ->
        Tables.update_field!(context.workspace.id, context.user.id, context.parent_field.id, %{
          "tableId" => context.table.id,
          "config" => %{
            "targetTableId" => context.table.id,
            "cardinality" => "many"
          }
        })
      end
    end

    test "hides restricted sub-tasks from counts and never leaks restricted parent titles",
         context do
      member =
        workspace_user_fixture!(context.workspace, %{
          email: "subtask-member-#{System.unique_integer([:positive])}@example.local",
          name: "Member",
          account_type: "member"
        })

      Tasks.create_view_source!(context.workspace.id, member.id, Ecto.UUID.generate(), %{
        "taskSourceId" => context.source.id
      })

      secret_parent = create_row!(context, "Confidential Layoffs")
      public_child = create_row!(context, "Update FAQ")
      secret_grandchild = create_row!(context, "Internal Legal Memo")

      link_parent!(context, public_child, secret_parent)
      link_parent!(context, secret_grandchild, public_child)

      # Restrict secret_parent and secret_grandchild so member cannot view them
      {:ok, _} =
        Backend.Permissions.update_resource(context.user, secret_parent, %{
          permission_mode: "restricted"
        })

      {:ok, _} =
        Backend.Permissions.update_resource(context.user, secret_grandchild, %{
          permission_mode: "restricted"
        })

      member_all = Tasks.serialize_workspace(context.workspace.id, member.id)
      assert Enum.map(member_all.tasks, & &1.id) == [public_child.id]
      [visible_child] = member_all.tasks
      assert visible_child.parentId == nil
      assert visible_child.parentTitle == nil
      assert visible_child.subtaskCount == 0
      assert visible_child.directSubtaskCount == 0

      {:ok, member_sub} = Tasks.list_subtasks(context.workspace.id, member.id, public_child.id)
      assert member_sub.ancestors == []
      assert member_sub.subtasks == []
      assert member_sub.progress == %{total: 0, completed: 0}

      # Owner still sees the full hierarchy
      {:ok, owner_sub} =
        Tasks.list_subtasks(context.workspace.id, context.user.id, public_child.id)

      assert owner_sub.ancestors == [%{id: secret_parent.id, title: "Confidential Layoffs"}]
      assert Enum.map(owner_sub.subtasks, & &1.id) == [secret_grandchild.id]
      assert owner_sub.progress == %{total: 1, completed: 0}
    end
  end

  defp link_parent!(context, child, parent) do
    Tables.set_cell!(context.workspace.id, context.user.id, %{
      "tableId" => context.table.id,
      "rowId" => child.id,
      "fieldId" => context.parent_field.id,
      "value" => [parent.id]
    })
  end

  defp create_field!(workspace, user, table, name, type, rank, config) do
    Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
      "tableId" => table.id,
      "name" => name,
      "type" => type,
      "rank" => rank,
      "config" => config
    })
  end

  defp create_row!(context, title) do
    row =
      Tables.create_row!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => context.table.id
      })

    title_field = Repo.get_by!(Field, table_id: context.table.id, type: :title, alive: true)

    Tables.set_cell!(context.workspace.id, context.user.id, %{
      "tableId" => context.table.id,
      "rowId" => row.id,
      "fieldId" => title_field.id,
      "value" => title
    })

    Repo.get!(Block, row.id)
  end
end
