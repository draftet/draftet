defmodule Backend.Monitoring.ProductTest do
  use Backend.DataCase, async: false

  import ExUnit.CaptureLog

  alias Backend.{Agents, Blocks, Branches, Messages, Repo, Tables, TransactionFixtures}
  alias Backend.Monitoring.{Metrics, Product}

  setup do
    test = self()
    id = make_ref()

    :telemetry.attach_many(
      id,
      for(event <- [:active, :feature, :size], do: [:backend, :product, event]),
      fn _event, %{count: count}, tags, _config -> send(test, {tags, count}) end,
      nil
    )

    Application.put_env(:backend, :product_min_group, 1)

    on_exit(fn ->
      :telemetry.detach(id)
      Application.delete_env(:backend, :product_min_group)
    end)
  end

  defp measured(acc \\ %{}) do
    receive do
      {tags, count} -> measured(Map.put(acc, tags, count))
    after
      0 -> acc
    end
  end

  defp measure do
    assert Product.measure() == :ok
    measured()
  end

  defp seen!(user, days_ago) do
    seen = DateTime.add(DateTime.utc_now(), -days_ago, :day)

    Repo.insert!(%Backend.Accounts.WorkspaceSession{
      token: :crypto.strong_rand_bytes(32),
      workspace_user_id: user.id,
      last_seen_at: seen,
      expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
    })
  end

  test "counts people once, by when they were last there, without agents" do
    before = measure()
    workspace = workspace_fixture!()
    today = workspace_user_fixture!(workspace)
    seen!(today, 0)
    seen!(today, 0)
    seen!(workspace_user_fixture!(workspace), 3)
    seen!(workspace_user_fixture!(workspace), 20)
    seen!(workspace_user_fixture!(workspace), 40)
    seen!(workspace_user_fixture!(workspace, %{account_type: "agent"}), 0)

    counts = measure()

    added = fn kind, period ->
      tags = %{kind: kind, period: period}
      counts[tags] - before[tags]
    end

    assert Enum.map(~w(1d 7d 30d), &added.("people", &1)) == [1, 2, 3]
    assert Enum.map(~w(1d 7d 30d), &added.("workspaces", &1)) == [1, 1, 1]
    assert counts[%{kind: "people"}] - before[%{kind: "people"}] == 4
    assert counts[%{kind: "workspaces"}] - before[%{kind: "workspaces"}] == 1
  end

  describe "features" do
    setup do
      before = measure()
      workspace = workspace_fixture!()
      user = workspace_user_fixture!(workspace, %{account_type: "owner"})
      page = Blocks.create_root_page!(workspace, user, "Plan")
      TransactionFixtures.create_block!(workspace, user, page.id, "one")
      %{before: before, workspace: workspace, user: user, page: page}
    end

    # The features used in the last `period` by workspaces that hadn't before.
    defp used(before, period) do
      counts = measure()

      for feature <- ~w(pages tables chat agents apps branches),
          tags = %{feature: feature, period: period},
          _ <- List.duplicate(feature, counts[tags] - before[tags]),
          do: feature
    end

    test "count each workspace once, while its use is recent", context do
      %{workspace: workspace, user: user, page: page} = context
      TransactionFixtures.create_block!(workspace, user, page.id, "two")
      assert used(context.before, "7d") == ["pages"]

      Repo.query!(
        "UPDATE blocks SET updated_at = now() - interval '10 days' WHERE workspace_id = $1",
        [Ecto.UUID.dump!(workspace.id)]
      )

      assert used(context.before, "7d") == []
      assert used(context.before, "30d") == ["pages"]
    end

    test "are each told apart", %{workspace: workspace, user: user, page: page} = context do
      table = Blocks.create_child!(page, user, %{type: :table, text: "T"})
      assert used(context.before, "7d") == ["pages"]

      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})
      assert used(context.before, "7d") == ["pages", "tables"]

      {:ok, channel} = Messages.create_channel(user, workspace.id)
      {:ok, _} = Messages.create_message(user, channel.id, %{body: "hello"})
      assert used(context.before, "7d") == ["pages", "tables", "chat"]

      Branches.create!(user, Repo.get!(Blocks.Block, page.id), "Draft")
      assert used(context.before, "7d") == ["pages", "tables", "chat", "branches"]

      {:ok, agent} = Agents.create_agent(user, "Helper")
      {:ok, _} = Agents.start_session(user, agent.id, %{"prompt" => "Help"})
      app = Blocks.create_child!(page, user, %{type: :app, text: "App"})

      Repo.insert!(%Backend.Apps.Deployment{
        workspace_id: workspace.id,
        app_block_id: app.id,
        version: 1
      })

      assert used(context.before, "7d") == ~w(pages tables chat agents apps branches)
    end
  end

  test "hides what few did, but not how much there is" do
    Application.delete_env(:backend, :product_min_group)
    workspace = workspace_fixture!()
    for _ <- 1..4, do: seen!(workspace_user_fixture!(workspace), 0)

    counts = measure()
    assert counts[%{kind: "people", period: "1d"}] == 0
    assert counts[%{kind: "people"}] >= 4

    seen!(workspace_user_fixture!(workspace), 0)
    assert measure()[%{kind: "people", period: "1d"}] == 5
  end

  test "Prometheus gets the totals; without a database they are missing, not the server" do
    start_supervised!(Metrics)
    Product.measure()
    body = IO.iodata_to_binary(Metrics.export())
    assert body =~ ~s(draftet_product_active{kind="people",period="30d"})
    assert body =~ ~s(draftet_product_feature_workspaces{feature="tables",period="7d"})
    assert body =~ ~s(draftet_product_size{kind="pages"})

    assert capture_log(fn -> Task.await(Task.async(fn -> without_database() end)) end) =~
             "couldn't count usage"
  end

  defp without_database do
    Repo.put_dynamic_repo(:no_such_repo)
    assert Product.measure() == :ok
  end
end
