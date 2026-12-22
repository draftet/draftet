defmodule Backend.PageVersionsTest do
  # Page versions are stamped when a transaction commits, so these tests commit for real (no
  # sandbox transaction) and delete their workspace afterwards.
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Backend.{Accounts, Blocks, Repo}
  alias Backend.Blocks.Block
  alias Backend.Workspaces.Workspace

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    suffix = System.unique_integer([:positive])

    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Versions Owner",
        email: "versions-#{suffix}@example.local",
        password: "very-secure-password",
        workspace_name: "Versions #{suffix}"
      })

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
      Repo.delete_all(from w in Workspace, where: w.id == ^workspace.id)
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    end)

    first = Blocks.create_child!(root, owner, %{type: :page, text: "First"})
    second = Blocks.create_child!(root, owner, %{type: :page, text: "Second"})
    text = Blocks.create_child!(first, owner, %{type: :text, text: "Inside"})

    %{workspace: workspace, root: root, first: first, second: second, text: text}
  end

  test "a change stamps its page with the next sequence, once per transaction", context do
    before = latest(context.workspace)

    Repo.transaction(fn ->
      set_text(context.text.id, "a")
      set_text(context.second.id, "b")
      set_text(context.text.id, "c")
    end)

    assert versions(context.workspace, before) == %{
             context.first.id => before + 1,
             context.second.id => before + 1
           }

    set_text(context.text.id, "d")
    assert versions(context.workspace, before + 1) == %{context.first.id => before + 2}
  end

  test "writing the same values changes nothing", context do
    before = latest(context.workspace)
    Repo.update_all(from(b in Block, where: b.id == ^context.text.id), set: [text: "Inside"])
    assert versions(context.workspace, before) == %{}
  end

  test "a move changes both pages, a delete keeps the page's version", context do
    before = latest(context.workspace)

    Repo.update_all(from(b in Block, where: b.id == ^context.text.id),
      set: [parent_id: context.second.id]
    )

    assert Map.keys(versions(context.workspace, before)) |> Enum.sort() ==
             Enum.sort([context.first.id, context.second.id])

    before = latest(context.workspace)
    Repo.delete!(Repo.get!(Block, context.text.id))
    Repo.delete!(Repo.get!(Block, context.second.id))
    assert Map.keys(versions(context.workspace, before)) == [context.second.id]
  end

  test "transactions don't wait on each other, and sequences follow commit order", context do
    test = self()

    slow =
      Task.async(fn ->
        Repo.transaction(fn ->
          set_text(context.text.id, "slow")
          send(test, :written)
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive :written
    # Would wait for the slow transaction if the sequence were taken at its first write.
    Task.async(fn -> set_text(context.second.id, "fast") end) |> Task.await(1_000)
    fast = version(context.second.id)

    send(slow.pid, :commit)
    Task.await(slow)
    assert version(context.first.id) == fast + 1
  end

  defp set_text(id, text),
    do: Repo.update_all(from(b in Block, where: b.id == ^id), set: [text: text])

  defp latest(workspace) do
    Repo.one(
      from s in "workspace_page_sequences",
        where: s.workspace_id == type(^workspace.id, Ecto.UUID),
        select: s.last_sequence
    ) || 0
  end

  defp versions(workspace, after_sequence) do
    Repo.all(
      from v in "page_versions",
        where: v.workspace_id == type(^workspace.id, Ecto.UUID) and v.sequence > ^after_sequence,
        select: {type(v.page_id, Ecto.UUID), v.sequence}
    )
    |> Map.new()
  end

  defp version(page_id) do
    Repo.one(
      from v in "page_versions",
        where: v.page_id == type(^page_id, Ecto.UUID),
        select: v.sequence
    )
  end
end
