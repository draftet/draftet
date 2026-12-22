defmodule Backend.MessagingLoadTest do
  @moduledoc """
  Load test for messaging: live fan-out to online sessions, concurrent writes, and reads on a
  long channel.

  Excluded from normal runs. Its partition uses a real connection pool instead of the sandbox,
  so delivery processes share connections like in production:

      MIX_TEST_PARTITION=_msg_load mix test --only load test/load/messaging_load_test.exs

  `LOAD_SESSIONS` (default `10,100,300`), `LOAD_WRITERS` (default `1,4,16`) and
  `LOAD_MESSAGES` (default `100000`) set the sizes. The report is printed and written to
  `tmp/messaging_load.md`.
  """

  use ExUnit.Case

  import Ecto.Query

  alias Backend.{Accounts, Messages, Permissions, Repo, Workspaces}
  alias Backend.Messages.{Conversation, Message}
  alias Backend.WorkspaceDelivery.Session

  @moduletag :load
  @moduletag timeout: :infinity

  @paced_messages 10
  @burst_messages 50
  @writes_per_writer 50
  @latency_runs 15
  @private_readers 10
  @private_burst 200
  @space_pages 100
  # The worst case for grant classes: shares make users differ.
  @shared_pages 200
  @shares_per_user 20
  @groups 50
  @groups_per_user 3
  @shares_per_group 5
  @churn 200

  setup_all do
    direct = Application.get_env(:backend, :workspace_delivery_direct_events)
    Application.put_env(:backend, :workspace_delivery_direct_events, true)
    on_exit(fn -> Application.put_env(:backend, :workspace_delivery_direct_events, direct) end)
    :ok
  end

  test "live fan-out to online sessions" do
    sizes = env_sizes("LOAD_SESSIONS", "10,100,300")
    %{workspace: workspace, users: [author | users]} = fixture(Enum.max(sizes) + 1)
    {:ok, channel} = Messages.create_channel(author, workspace.id)

    rows =
      for size <- sizes do
        sessions = start_sessions(workspace, Enum.take(users, size))

        {paced, paced_queries} =
          count_queries(fn ->
            for i <- 1..@paced_messages do
              started = now()
              {:ok, {_message, event}} = post(author, channel, "paced #{i}")
              await_deliveries(MapSet.new([event.id]), size)
              now() - started
            end
          end)

        started = now()

        event_ids =
          for i <- 1..@burst_messages do
            {:ok, {_message, event}} = post(author, channel, "burst #{i}")
            event.id
          end

        posted = now() - started
        await_deliveries(MapSet.new(event_ids), size * @burst_messages)
        drained = now() - started

        stop_sessions(sessions)

        [
          size,
          ms(percentile(paced, 50)),
          ms(percentile(paced, 95)),
          round(paced_queries / @paced_messages),
          ms(posted),
          ms(drained),
          round(size * @burst_messages / (drained / 1_000_000))
        ]
      end

    report(
      "Live fan-out",
      "One author posts to a channel every online session can see. Paced: one message at a " <>
        "time, until every session has it. Burst: #{@burst_messages} messages at once.",
      [
        "Sessions",
        "Paced p50 ms",
        "Paced p95 ms",
        "Queries per message",
        "Burst posted ms",
        "Burst delivered ms",
        "Deliveries/s"
      ],
      rows
    )
  end

  test "fan-out to a channel few online sessions can see" do
    sizes = env_sizes("LOAD_SESSIONS", "10,100,300")
    %{workspace: workspace, users: [author | guests]} = fixture(Enum.max(sizes) + 1, "guest")
    {:ok, channel} = Messages.create_channel(author, workspace.id)
    readers = Enum.take(guests, @private_readers)
    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")

    for reader <- readers do
      {:ok, _} =
        Permissions.create_binding(author, workspace, %{
          principalType: "user",
          principalId: reader.id,
          roleId: viewer.id,
          scopeType: "space",
          scopeId: channel.space_id
        })
    end

    rows =
      for size <- sizes do
        sessions = start_sessions(workspace, Enum.take(guests, size))
        recipients = min(size, @private_readers)
        # Warm: every session has loaded its user's answers.
        {:ok, {_message, event}} = post(author, channel, "warm")
        await_deliveries(MapSet.new([event.id]), recipients)

        {paced, paced_queries} =
          count_queries(fn ->
            for i <- 1..@paced_messages do
              started = now()
              {:ok, {_message, event}} = post(author, channel, "paced #{i}")
              await_deliveries(MapSet.new([event.id]), recipients)
              now() - started
            end
          end)

        started = now()

        event_ids =
          1..@private_burst
          |> Task.async_stream(
            fn i ->
              {:ok, {_message, event}} = post(author, channel, "burst #{i}")
              event.id
            end,
            max_concurrency: 16,
            timeout: :infinity
          )
          |> Enum.map(fn {:ok, id} -> id end)

        await_deliveries(MapSet.new(event_ids), recipients * @private_burst)
        drained = now() - started
        # Until every session has seen the last one, also those it isn't for.
        await_idle(sessions)
        settled = now() - started
        stop_sessions(sessions)

        [
          size,
          recipients,
          ms(percentile(paced, 50)),
          ms(percentile(paced, 95)),
          round(paced_queries / @paced_messages),
          ms(drained),
          ms(settled),
          round(@private_burst / (drained / 1_000_000))
        ]
      end

    report(
      "Fan-out to a private channel",
      "Online guests, of whom #{@private_readers} can see the channel. Paced: one message at " <>
        "a time. Burst: 16 writers post #{@private_burst} messages at once.",
      [
        "Sessions",
        "Recipients",
        "Paced p50 ms",
        "Paced p95 ms",
        "Queries per message",
        "Burst delivered ms",
        "All sessions idle ms",
        "Messages/s"
      ],
      rows
    )
  end

  test "a permission change while everyone is online" do
    sizes = env_sizes("LOAD_SESSIONS", "10,100,300")
    %{workspace: workspace, users: [author | users]} = fixture(Enum.max(sizes) + 1)
    {:ok, channel} = Messages.create_channel(author, workspace.id)
    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")

    rows =
      for size <- sizes do
        sessions = start_sessions(workspace, Enum.take(users, size))
        {:ok, {_message, event}} = post(author, channel, "warm")
        await_deliveries(MapSet.new([event.id]), size)

        {elapsed, queries} =
          count_queries(fn ->
            started = now()

            {:ok, binding} =
              Permissions.create_binding(author, workspace, %{
                principalType: "user",
                principalId: hd(users).id,
                roleId: viewer.id,
                scopeType: "space",
                scopeId: channel.space_id
              })

            {:ok, {_message, event}} = post(author, channel, "after the change")
            await_deliveries(MapSet.new([event.id]), size)
            elapsed = now() - started
            # Every session has rechecked; wait for the answers to settle before the next size.
            Process.sleep(200)

            {:ok, _} =
              Permissions.delete_binding(
                author,
                Permissions.get_binding!(workspace.id, binding.id)
              )

            elapsed
          end)

        stop_sessions(sessions)
        [size, ms(elapsed), queries]
      end

    report(
      "Permission change while online",
      "A binding is added, then a message posted to a channel every online session can see: " <>
        "until every session has it. Queries include adding and removing the binding.",
      ["Sessions", "Message delivered ms", "Queries"],
      rows
    )
  end

  test "page edits to online sessions" do
    sizes = env_sizes("LOAD_SESSIONS", "10,100,300")
    %{workspace: workspace, users: [author | users]} = fixture(Enum.max(sizes) + 1)
    page = Backend.Blocks.create_root_page!(workspace, author, "Shared")
    text = insert_text_block!(page, author)
    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")

    rows =
      for size <- sizes do
        sessions = start_sessions(workspace, Enum.take(users, size))
        event = edit_page(author, text)
        await_deliveries(MapSet.new([event.id]), size)

        {paced, paced_queries} =
          count_queries(fn ->
            for _ <- 1..@paced_messages do
              started = now()
              event = edit_page(author, text)
              await_deliveries(MapSet.new([event.id]), size)
              now() - started
            end
          end)

        # The first edit after a permission change, when every session's answers are stale.
        {:ok, binding} =
          Permissions.create_binding(author, workspace, %{
            principalType: "user",
            principalId: hd(users).id,
            roleId: viewer.id,
            scopeType: "space",
            scopeId: page.space_id
          })

        {after_change, after_change_queries} =
          count_queries(fn ->
            started = now()
            event = edit_page(author, text)
            await_deliveries(MapSet.new([event.id]), size)
            await_idle(sessions)
            now() - started
          end)

        {:ok, _} =
          Permissions.delete_binding(author, Permissions.get_binding!(workspace.id, binding.id))

        stop_sessions(sessions)

        [
          size,
          ms(percentile(paced, 50)),
          ms(percentile(paced, 95)),
          round(paced_queries / @paced_messages),
          ms(after_change),
          after_change_queries
        ]
      end

    report(
      "Page edits",
      "One author edits a page every online session can see, one edit at a time, until " <>
        "every session has it; then one edit right after a permission change.",
      [
        "Sessions",
        "p50 ms",
        "p95 ms",
        "Queries per edit",
        "After a permission change ms",
        "Queries"
      ],
      rows
    )
  end

  test "sidebar changes to online sessions" do
    sizes = env_sizes("LOAD_SESSIONS", "10,100,300")
    interval = Application.get_env(:backend, :workspace_page_changes_interval_ms)
    Application.put_env(:backend, :workspace_page_changes_interval_ms, 0)

    on_exit(fn ->
      Application.put_env(:backend, :workspace_page_changes_interval_ms, interval || 2_000)
    end)

    %{workspace: workspace, users: [author | users]} = fixture(Enum.max(sizes) + 1)
    page = Backend.Blocks.create_root_page!(workspace, author, "Shared")
    for i <- 2..@space_pages, do: Backend.Blocks.create_root_page!(workspace, author, "Page #{i}")
    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")
    editor = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "editor")

    rows =
      for size <- sizes do
        sessions = start_sessions(workspace, Enum.take(users, size))
        rename_page(author, page, "warm")
        await_page(page.id, size)

        {paced, paced_queries} =
          count_queries(fn ->
            for i <- 1..@paced_messages do
              started = now()
              rename_page(author, page, "paced #{i}")
              await_page(page.id, size)
              now() - started
            end
          end)

        # The binding stamps its pages, so the recheck after it happens before the rename.
        change = fn principal_type, principal_id, role ->
          {{elapsed, binding}, queries} =
            count_queries(fn ->
              started = now()

              {:ok, binding} =
                Permissions.create_binding(author, workspace, %{
                  principalType: principal_type,
                  principalId: principal_id,
                  roleId: role.id,
                  scopeType: "space",
                  scopeId: page.space_id
                })

              rename_page(author, page, "after the change")
              await_page(page.id, size)
              {now() - started, binding}
            end)

          {:ok, _} =
            Permissions.delete_binding(
              author,
              Permissions.get_binding!(workspace.id, binding.id)
            )

          Process.sleep(500)
          await_idle(sessions)
          flush()
          {elapsed, queries}
        end

        {after_change, after_change_queries} = change.("user", hd(users).id, viewer)

        {members_change, members_change_queries} =
          change.("workspace_members", workspace.id, editor)

        stop_sessions(sessions)

        [
          size,
          ms(percentile(paced, 50)),
          ms(percentile(paced, 95)),
          round(paced_queries / @paced_messages),
          ms(after_change),
          after_change_queries,
          ms(members_change),
          members_change_queries
        ]
      end

    report(
      "Sidebar changes",
      "One author renames a page every online session can see, one rename at a time, until " <>
        "every session has it in pages.changed; then a binding on its Space of #{@space_pages} " <>
        "pages is added and the page renamed, until every session has the rename: viewer for " <>
        "one user, then editor for all members. Queries include adding the binding.",
      [
        "Sessions",
        "p50 ms",
        "p95 ms",
        "Queries per rename",
        "User binding ms",
        "Queries",
        "Members binding ms",
        "Queries"
      ],
      rows
    )
  end

  test "sidebar changes when every user has pages shared with them" do
    sizes = env_sizes("LOAD_SESSIONS", "10,100,300")
    interval = Application.get_env(:backend, :workspace_page_changes_interval_ms)
    Application.put_env(:backend, :workspace_page_changes_interval_ms, 0)

    on_exit(fn ->
      Application.put_env(:backend, :workspace_page_changes_interval_ms, interval || 2_000)
    end)

    %{workspace: workspace, users: [author, plain | users]} =
      fixture(Enum.max(sizes) + @churn + 2)

    shares = share_everything!(workspace, author, users)
    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")
    [open | _] = shares.open
    restricted = Enum.max_by(shares.restricted, &MapSet.size(shares.viewers[&1.id]))
    pages = shares.open ++ shares.restricted

    # What each user can see of the pages, from the shares written, and for the pages everyone
    # sees from a member they aren't shared with.
    base =
      Backend.Authz.with_fresh_cache(fn ->
        Backend.Authz.effective_capability_mask(plain, open)
      end)

    open_ids = MapSet.new(shares.open, & &1.id)
    {:ok, everyones_channel} = Messages.create_channel(author, workspace.id)
    page_chat = Messages.create_channel_for_block!(restricted, author.id)

    expected = fn user_id, page_ids ->
      for id <- page_ids,
          mask =
            Bitwise.bor(
              if(MapSet.member?(open_ids, id), do: base, else: 0),
              get_in(shares.masks, [id, user_id]) || 0
            ),
          Backend.Permissions.Capabilities.includes?(mask, :view),
          into: %{},
          do: {id, Backend.Authz.encode_mask(mask)}
    end

    rows =
      for size <- sizes do
        online = Enum.take(users, size)
        # Every tenth user has a second session.
        {sessions, channels} = start_channels(workspace, online ++ Enum.take_every(online, 10))

        sessions_of = fn user_ids ->
          Enum.count(channels, &MapSet.member?(user_ids, elem(&1, 0)))
        end

        rename_page(author, open, "warm")
        await_page(open.id, length(channels))

        {open_ms, open_queries} =
          count_queries(fn ->
            for i <- 1..@latency_runs do
              started = now()
              rename_page(author, open, "open #{i}")
              await_page(open.id, length(channels))
              now() - started
            end
          end)

        started = now()
        rename_page(author, restricted, "restricted")
        await_page(restricted.id, sessions_of.(shares.viewers[restricted.id]))
        restricted_ms = now() - started
        await_idle(sessions)
        collect(channels)
        flush()

        # Every page of the Space at once, each with its own shares: every session must get
        # exactly what its user can see, with their capabilities.
        {{all, all_queries}, all_memory} =
          peak_memory(fn ->
            count_queries(fn ->
              started = now()
              rename_pages(author, pages, "all #{size}")
              await_page(open.id, length(channels))
              started
            end)
          end)

        await_idle(sessions)
        flush()
        page_ids = Enum.map(pages, & &1.id)

        all_ms =
          for {user_id, pid} <- channels do
            %{rows: got, last_at: last_at} = collect_one(pid)
            want = expected.(user_id, page_ids)

            if got != want,
              do:
                flunk(
                  "session of #{user_id}: #{map_size(got)} pages, #{map_size(want)} expected, " <>
                    "#{Enum.count(want, fn {id, access} -> got[id] != access end)} differ"
                )

            last_at - all
          end

        # One user is given a restricted page they don't see.
        user = hd(online)

        given =
          Enum.find(shares.restricted, &(not MapSet.member?(shares.viewers[&1.id], user.id)))

        {{grant_ms, binding}, grant_queries} =
          count_queries(fn ->
            started = now()

            {:ok, binding} =
              Permissions.create_binding(author, workspace, %{
                principalType: "user",
                principalId: user.id,
                roleId: viewer.id,
                scopeType: "resource",
                scopeId: given.id
              })

            await_page(given.id, sessions_of.(MapSet.new([user.id])))
            {now() - started, binding}
          end)

        await_idle(sessions)

        for {user_id, pid} <- channels, user_id == user.id do
          %{rows: got} = collect_one(pid)

          assert got == %{
                   given.id =>
                     Backend.Authz.encode_mask(
                       Bitwise.bor(
                         viewer.capability_mask,
                         get_in(shares.masks, [given.id, user.id]) || 0
                       )
                     )
                 }
        end

        {:ok, _} =
          Permissions.delete_binding(author, Permissions.get_binding!(workspace.id, binding.id))

        Process.sleep(500)
        await_idle(sessions)
        collect(channels)
        flush()

        # Messages to a channel everyone sees and to the restricted page's chat: exactly the
        # sessions whose user can see it get them.
        everyone = MapSet.new(channels, &elem(&1, 1))

        chat_viewers =
          for {user_id, pid} <- channels,
              Map.has_key?(expected.(user_id, [restricted.id]), restricted.id),
              into: MapSet.new(),
              do: pid

        message_ms =
          for i <- 1..@latency_runs,
              do: message_to(author, everyones_channel, "all #{i}", everyone, sessions, channels)

        chat_ms =
          for i <- 1..@latency_runs,
              do: message_to(author, page_chat, "chat #{i}", chat_viewers, sessions, channels)

        workers = page_workers(workspace.id)

        # Sessions come and go, then a change.
        churned = Enum.slice(users, size, @churn)
        {leaving, staying} = Enum.split(channels, @churn)
        stop_channels(leaving)
        {joined_sessions, joined} = start_channels(workspace, churned)
        started = now()
        rename_page(author, open, "after churn")
        await_page(open.id, length(staying) + length(joined))
        churn_ms = now() - started

        stop_channels(staying ++ joined)
        _ = joined_sessions

        [
          size,
          length(channels),
          workers,
          ms(percentile(open_ms, 50)),
          round(open_queries / @latency_runs),
          ms(restricted_ms),
          ms(percentile(all_ms, 50)),
          ms(percentile(all_ms, 95)),
          ms(percentile(all_ms, 99)),
          ms(Enum.max(all_ms)),
          all_queries,
          all_memory,
          ms(grant_ms),
          grant_queries,
          ms(percentile(message_ms, 50)),
          ms(percentile(message_ms, 95)),
          MapSet.size(chat_viewers),
          ms(percentile(chat_ms, 50)),
          ms(percentile(chat_ms, 95)),
          ms(churn_ms)
        ]
      end

    report(
      "Sidebar changes with shared pages",
      "Every user has #{@shares_per_user} of #{@shared_pages} pages shared with them directly " <>
        "(viewer or editor), is in #{@groups_per_user} of #{@groups} groups that have " <>
        "#{@shares_per_group} pages each, and half the pages are restricted; every tenth user has " <>
        "a second session. A page everyone sees renamed (p50); the restricted page shared most " <>
        "renamed, until its viewers have it; all #{@shared_pages} pages renamed at once, until " <>
        "each session has them, checked against the shares: exactly the pages its user sees, " <>
        "with their capabilities; one user given a page, until they have it; messages to a " <>
        "channel everyone sees and to the restricted page's chat, until each session that may " <>
        "see them has them, checked: exactly those; #{@churn} sessions leave and #{@churn} " <>
        "join, then a rename.",
      [
        "Users",
        "Sessions",
        "Workers",
        "Open page p50 ms",
        "Queries",
        "Restricted page ms",
        "All pages p50 ms",
        "p95",
        "p99",
        "max",
        "Queries",
        "Peak memory MB",
        "Page given ms",
        "Queries",
        "Message to all p50 ms",
        "p95",
        "Chat viewers' sessions",
        "Chat message p50 ms",
        "p95",
        "After churn ms"
      ],
      rows
    )
  end

  test "concurrent writes" do
    sizes = env_sizes("LOAD_WRITERS", "1,4,16")
    # Owners, since members can't post in channels of the shared space.
    %{workspace: workspace, users: users} = fixture(Enum.max(sizes), "owner")
    {:ok, shared} = Messages.create_channel(hd(users), workspace.id)

    rows =
      for writers <- sizes, mode <- [:one_channel, :own_channel] do
        authors = Enum.take(users, writers)

        channels =
          Map.new(authors, fn author ->
            channel =
              if mode == :own_channel do
                {:ok, channel} = Messages.create_channel(author, workspace.id)
                channel
              else
                shared
              end

            {author.id, channel}
          end)

        started = now()
        cpu = cpu_ms()

        {latencies, db} =
          measure_db(fn ->
            authors
            |> Task.async_stream(
              fn author ->
                Process.put(:messaging_load_writer, true)

                for i <- 1..@writes_per_writer do
                  {elapsed, {:ok, _}} =
                    :timer.tc(fn -> post(author, channels[author.id], "write #{i}") end)

                  elapsed
                end
              end,
              max_concurrency: writers,
              timeout: :infinity
            )
            |> Enum.flat_map(fn {:ok, latencies} -> latencies end)
          end)

        elapsed = now() - started

        {beam_cpu, postgres_cpu} =
          cpu_ms() |> then(fn {b, p} -> {b - elem(cpu, 0), p - elem(cpu, 1)} end)

        count = length(latencies)
        latency = Enum.sum(latencies) / count

        [
          writers,
          if(mode == :one_channel, do: "one", else: "one each"),
          round(count / (elapsed / 1_000_000)),
          ms(percentile(latencies, 50)),
          ms(percentile(latencies, 95)),
          round(db.count / count),
          ms(db.query / count),
          ms(db.queue / count),
          ms(latency - (db.query + db.queue) / count),
          round(beam_cpu / (elapsed / 1000) * 100),
          round(postgres_cpu / (elapsed / 1000) * 100)
        ]
      end

    report(
      "Concurrent writes",
      "Writers in one workspace post #{@writes_per_writer} messages each, no sessions " <>
        "online. A message's mean latency split into running queries (Postgres and the " <>
        "round trip), waiting for a pooled connection, and the rest (Elixir). CPU in % of " <>
        "one core, out of #{System.schedulers_online() * 100}%.",
      [
        "Writers",
        "Channels",
        "Messages/s",
        "p50 ms",
        "p95 ms",
        "Queries per message",
        "Queries ms",
        "Pool wait ms",
        "Elixir ms",
        "BEAM CPU %",
        "Postgres CPU %"
      ],
      rows
    )
  end

  test "reads on a long channel" do
    [count] = env_sizes("LOAD_MESSAGES", "100000")
    %{workspace: workspace, users: [author, reader | _]} = fixture(2)
    {:ok, channel} = Messages.create_channel(author, workspace.id)

    {seeded, ids} = :timer.tc(fn -> seed_messages!(channel, author, count) end)
    middle = Enum.at(ids, div(count, 2))

    # Threads on the latest page, so its thread summaries have replies to count.
    for parent_id <- Enum.take(ids, -20) do
      {:ok, thread} = Messages.create_thread(author, parent_id)
      for i <- 1..5, do: {:ok, _} = Messages.create_message(author, thread.id, %{body: "r#{i}"})
    end

    Repo.query!("ANALYZE messages")

    cases = [
      {"latest page", fn -> Messages.list_latest_messages_page(reader, channel.id) end},
      {"page before middle", fn -> Messages.list_messages_before(reader, channel.id, middle) end},
      {"page around middle", fn -> Messages.list_messages_around(reader, channel.id, middle) end},
      {"read summary, all unread", fn -> Messages.read_summary(reader, channel.id) end},
      {"unread counts, all unread", fn -> Messages.unread_counts(reader, workspace.id) end},
      {"join reply (latest page + read summary)",
       fn ->
         Messages.list_latest_messages_page(reader, channel.id)
         Messages.read_summary(reader, channel.id)
       end}
    ]

    rows =
      for {name, fun} <- cases do
        fun.()

        {latencies, queries} =
          count_queries(fn ->
            for _ <- 1..@latency_runs, do: fun |> :timer.tc() |> elem(0)
          end)

        [
          name,
          ms(percentile(latencies, 50)),
          ms(percentile(latencies, 95)),
          round(queries / @latency_runs)
        ]
      end

    report(
      "Reads on a long channel",
      "#{count} messages (1% deleted, seeded in #{ms(seeded)} ms), read by a member who has " <>
        "read none of them.",
      ["Read", "p50 ms", "p95 ms", "Queries"],
      rows
    )
  end

  # Fixtures

  defp fixture(user_count, account_type \\ "member") do
    workspace = Workspaces.create_workspace!(%{name: "Messaging load #{unique()}"})
    Permissions.ensure_bootstrapped!(workspace)

    users =
      for i <- 1..user_count do
        {:ok, {user, _identity}} =
          Accounts.register_workspace_user(workspace, %{
            name: "Load User #{i}",
            email: "load-#{unique()}@example.local",
            password: "very-secure-password",
            account_type: if(i == 1, do: "owner", else: account_type)
          })

        user
      end

    %{workspace: workspace, users: users}
  end

  defp seed_messages!(%Conversation{} = channel, author, count) do
    start = DateTime.add(DateTime.utc_now(), -count, :second)

    1..count
    |> Enum.chunk_every(5_000)
    |> Enum.flat_map(fn chunk ->
      rows =
        Enum.map(chunk, fn i ->
          at = DateTime.add(start, i, :second)

          %{
            id: Ecto.UUID.generate(),
            conversation_id: channel.id,
            workspace_id: channel.workspace_id,
            author_id: author.id,
            body: "message #{i}",
            body_format: "plain",
            deleted_at: if(rem(i, 100) == 0, do: at),
            inserted_at: at,
            updated_at: at
          }
        end)

      Repo.insert_all(Message, rows)
      rows |> Enum.reject(& &1.deleted_at) |> Enum.map(& &1.id)
    end)
  end

  # Each session delivers to a channel of its own, as a socket's, which tells this process
  # what came: one process taking every session's pages would measure itself.
  defp start_sessions(workspace, users), do: elem(start_channels(workspace, users), 0)

  # The sessions, and `[{user_id, channel}]`, a channel per session.
  defp start_channels(workspace, users) do
    test = self()
    before = MapSet.new(session_pids())

    channels =
      for user <- users do
        channel = spawn_link(fn -> forward(test) end)
        {:ok, _} = Session.start_new(workspace.id, user, channel)
        {user.id, channel}
      end

    # Subscribing happens after start; wait until the dispatcher knows every session.
    Process.sleep(500)
    {Enum.reject(session_pids(), &MapSet.member?(before, &1)), channels}
  end

  defp session_pids do
    Backend.WorkspaceDelivery.SessionSupervisor
    |> DynamicSupervisor.which_children()
    |> Enum.map(fn {_, pid, _, _} -> pid end)
  end

  defp stop_channels(channels) do
    pids = MapSet.new(channels, &elem(&1, 1))

    for pid <- session_pids(),
        %{channel_pid: channel} = :sys.get_state(pid),
        MapSet.member?(pids, channel),
        do: DynamicSupervisor.terminate_child(Backend.WorkspaceDelivery.SessionSupervisor, pid)

    flush()
  end

  # Encodes what comes as the socket would, keeps the pages for `collect_one/1`, and tells the
  # test.
  defp forward(test, kept \\ [], last_at \\ nil) do
    receive do
      {:workspace_session_envelope, %{type: "pages.changed"} = envelope} ->
        _ = Jason.encode_to_iodata!(envelope)
        at = now()
        send(test, {:workspace_session_envelope, envelope})
        forward(test, [envelope.data | kept], at)

      {:workspace_session_envelope, envelope} ->
        _ = Jason.encode_to_iodata!(envelope)
        envelope = envelope |> Map.delete(:data) |> Map.put(:channel, self())
        send(test, {:workspace_session_envelope, envelope})
        forward(test, kept, last_at)

      {:collect, from} ->
        send(from, {:collected, self(), %{rows: received(Enum.reverse(kept)), last_at: last_at}})
        forward(test, [], nil)
    end
  end

  # The pages a client has from `changes`, in order, as `%{page_id => access}`.
  defp received(changes) do
    Enum.reduce(changes, %{}, fn data, rows ->
      rows =
        data.pages
        |> Jason.encode!()
        |> Jason.decode!()
        |> Enum.reduce(rows, &Map.put(&2, &1["id"], &1["access"]))

      Map.drop(rows, data.removed)
    end)
  end

  defp collect_one(pid) do
    send(pid, {:collect, self()})

    receive do
      {:collected, ^pid, collected} -> collected
    after
      60_000 -> flunk("channel didn't answer")
    end
  end

  defp collect(channels), do: Enum.each(channels, fn {_user_id, pid} -> collect_one(pid) end)

  # The VM's memory at most while `fun` runs, in MB.
  defp peak_memory(fun) do
    test = self()

    sampler =
      spawn_link(fn ->
        sample = fn sample, peak ->
          receive do
            :stop -> send(test, {:peak, peak})
          after
            20 -> sample.(sample, max(peak, :erlang.memory(:total)))
          end
        end

        sample.(sample, :erlang.memory(:total))
      end)

    result = fun.()
    send(sampler, :stop)

    receive do
      {:peak, peak} -> {result, div(peak, 1_000_000)}
    end
  end

  defp await_idle(pids) do
    for pid <- pids, do: :sys.get_state(pid, :infinity)
    :ok
  end

  defp stop_sessions(pids) do
    for pid <- pids,
        do: DynamicSupervisor.terminate_child(Backend.WorkspaceDelivery.SessionSupervisor, pid)

    flush()
  end

  defp insert_text_block!(page, author) do
    Repo.insert!(
      Backend.Blocks.Block.system_changeset(%Backend.Blocks.Block{}, %{
        workspace_id: page.workspace_id,
        space_id: page.space_id,
        parent_id: page.id,
        type: :text,
        alive: true,
        children: [],
        properties: %{},
        created_by: author.id,
        updated_by: author.id
      })
    )
  end

  # The event of a committed edit to `block`, as `Backend.Operations` appends it.
  defp edit_page(author, block) do
    {:ok, event} =
      Backend.Events.transaction(fn ->
        Backend.Events.append!(block.workspace_id, "transaction.committed",
          actor_id: author.id,
          data: %{"blockIds" => [block.id], "contentChanged" => true, "textOnly" => true}
        )
      end)

    event
  end

  # A committed rename of `page`, stamped like any page change, with the event that wakes the
  # dispatcher.
  defp rename_page(author, page, title), do: rename_pages(author, [page], title)

  defp rename_pages(author, pages, title) do
    ids = Enum.map(pages, & &1.id)

    {:ok, _} =
      Backend.Events.transaction(fn ->
        {_, _} =
          from(b in Backend.Blocks.Block, where: b.id in ^ids)
          |> Repo.update_all(set: [properties: %{"title" => title}])

        Backend.Events.append!(hd(pages).workspace_id, "transaction.committed",
          actor_id: author.id,
          data: %{"blockIds" => ids, "contentChanged" => true, "textOnly" => true}
        )
      end)

    :ok
  end

  # Pages shared with every user and with groups, written directly: `%{open, restricted,
  # viewers}`, with who can see each restricted page.
  defp share_everything!(workspace, author, users) do
    :rand.seed(:exsss, {1, 2, 3})

    roles =
      Repo.all(
        from r in Permissions.Role,
          where: r.workspace_id == ^workspace.id and r.seed_key in ["viewer", "editor"]
      )

    pages =
      for i <- 1..@shared_pages,
          do: Backend.Blocks.create_root_page!(workspace, author, "Shared #{i}")

    {restricted, open} =
      pages |> Enum.with_index() |> Enum.split_with(fn {_, i} -> rem(i, 2) == 1 end)

    restricted = Enum.map(restricted, &elem(&1, 0))
    open = Enum.map(open, &elem(&1, 0))

    Repo.update_all(
      from(b in Backend.Blocks.Block, where: b.id in ^Enum.map(restricted, & &1.id)),
      set: [permission_mode: "restricted"]
    )

    groups =
      for i <- 1..@groups do
        {:ok, group} = Permissions.create_group(author, workspace, %{name: "Group #{i}"})
        group
      end

    at = DateTime.utc_now()

    memberships =
      for user <- users,
          group <- Enum.take_random(groups, @groups_per_user),
          do: %{
            id: Ecto.UUID.generate(),
            workspace_id: workspace.id,
            group_id: group.id,
            user_id: user.id,
            created_by_id: author.id,
            inserted_at: at
          }

    memberships
    |> Enum.chunk_every(5_000)
    |> Enum.each(&Repo.insert_all(Backend.Permissions.GroupMembership, &1))

    binding = fn type, principal, page, role ->
      %{
        id: Ecto.UUID.generate(),
        workspace_id: workspace.id,
        principal_type: type,
        principal_id: principal,
        role_id: role.id,
        scope_type: "resource",
        scope_id: page.id,
        applies_to_children: true,
        created_by_id: author.id,
        inserted_at: at,
        updated_at: at
      }
    end

    user_shares =
      for user <- users,
          page <- Enum.take_random(pages, @shares_per_user),
          do: {user.id, page.id, Enum.random(roles)}

    group_shares =
      for group <- groups,
          page <- Enum.take_random(pages, @shares_per_group),
          do: {group.id, page.id, Enum.random(roles)}

    page_by_id = Map.new(pages, &{&1.id, &1})

    (Enum.map(user_shares, fn {user_id, page_id, role} ->
       binding.("user", user_id, page_by_id[page_id], role)
     end) ++
       Enum.map(group_shares, fn {group_id, page_id, role} ->
         binding.("group", group_id, page_by_id[page_id], role)
       end))
    |> Enum.chunk_every(5_000)
    |> Enum.each(&Repo.insert_all(Permissions.RoleBinding, &1))

    members = Enum.group_by(memberships, & &1.group_id, & &1.user_id)

    # What the shares give each user on each page.
    masks =
      Enum.reduce(
        Enum.map(user_shares, fn {user_id, page_id, role} -> {[user_id], page_id, role} end) ++
          Enum.map(group_shares, fn {group_id, page_id, role} ->
            {Map.get(members, group_id, []), page_id, role}
          end),
        %{},
        fn {user_ids, page_id, role}, acc ->
          Enum.reduce(user_ids, acc, fn user_id, acc ->
            Map.update(acc, page_id, %{user_id => role.capability_mask}, fn users ->
              Map.update(
                users,
                user_id,
                role.capability_mask,
                &Bitwise.bor(&1, role.capability_mask)
              )
            end)
          end)
        end
      )

    user_shares = for {user_id, page_id, _role} <- user_shares, do: {user_id, page_id}
    group_shares = for {group_id, page_id, _role} <- group_shares, do: {group_id, page_id}

    viewers =
      Enum.reduce(user_shares, %{}, fn {user_id, page_id}, acc ->
        Map.update(acc, page_id, MapSet.new([user_id]), &MapSet.put(&1, user_id))
      end)

    viewers =
      Enum.reduce(group_shares, viewers, fn {group_id, page_id}, acc ->
        ids = MapSet.new(Map.get(members, group_id, []))
        Map.update(acc, page_id, ids, &MapSet.union(&1, ids))
      end)

    %{
      open: open,
      restricted: restricted,
      masks: masks,
      viewers: Map.new(pages, &{&1.id, Map.get(viewers, &1.id, MapSet.new())})
    }
  end

  # How many workers answer the dispatcher's users (`Backend.WorkspaceDelivery.PageWorker`).
  defp page_workers(workspace_id) do
    {:ok, pid, _} = Backend.WorkspaceDelivery.DispatcherRegistry.lookup(workspace_id)
    map_size(:sys.get_state(pid).workers)
  end

  defp await_page(_page_id, 0), do: :ok

  defp await_page(page_id, remaining) do
    receive do
      {:workspace_session_envelope, %{type: "pages.changed", data: %{pages: pages}}} ->
        if has_page?(pages, page_id),
          do: await_page(page_id, remaining - 1),
          else: await_page(page_id, remaining)

      {:workspace_session_envelope, _} ->
        await_page(page_id, remaining)
    after
      600_000 -> flunk("#{remaining} page changes missing")
    end
  end

  # Whether the encoded pages have `page_id`, read where they are.
  defp has_page?([], _page_id), do: false

  defp has_page?(%Jason.Fragment{encode: encode}, page_id) do
    encode.(nil)
    |> List.flatten()
    |> Enum.any?(&(is_binary(&1) and :binary.match(&1, page_id) != :nomatch))
  end

  defp post(author, channel, body) do
    Messages.create_message_with_event(author, channel.id, %{body: body})
  end

  # Posts, waits until the `expected` channels have it, and checks no other gets it.
  defp message_to(author, conversation, body, expected, sessions, channels) do
    started = now()
    {:ok, {_message, event}} = post(author, conversation, body)
    got = await_recipients(event.id, MapSet.size(expected), MapSet.new())
    elapsed = now() - started
    await_idle(sessions)
    collect(channels)
    got = drain_recipients(event.id, got)

    if got != expected,
      do:
        flunk(
          "#{MapSet.size(MapSet.difference(expected, got))} sessions missed the message, " <>
            "#{MapSet.size(MapSet.difference(got, expected))} got it without access"
        )

    elapsed
  end

  defp await_recipients(_event_id, 0, got), do: got

  defp await_recipients(event_id, remaining, got) do
    receive do
      {:workspace_session_envelope, %{eventId: ^event_id, channel: channel}} ->
        await_recipients(event_id, remaining - 1, MapSet.put(got, channel))

      {:workspace_session_envelope, _} ->
        await_recipients(event_id, remaining, got)
    after
      600_000 -> flunk("#{remaining} deliveries missing")
    end
  end

  defp drain_recipients(event_id, got) do
    receive do
      {:workspace_session_envelope, %{eventId: ^event_id, channel: channel}} ->
        drain_recipients(event_id, MapSet.put(got, channel))
    after
      0 -> got
    end
  end

  defp await_deliveries(_event_ids, 0), do: :ok

  defp await_deliveries(event_ids, remaining) do
    receive do
      {:workspace_session_envelope, %{eventId: id}} ->
        if MapSet.member?(event_ids, id),
          do: await_deliveries(event_ids, remaining - 1),
          else: await_deliveries(event_ids, remaining)
    after
      600_000 -> flunk("#{remaining} deliveries missing")
    end
  end

  defp flush do
    receive do
      {:workspace_session_envelope, _} -> flush()
    after
      0 -> :ok
    end
  end

  # Queries from every process while `fun` runs, delivery included.
  defp count_queries(fun) do
    counter = :counters.new(1, [:atomics])
    handler = "messaging-load-#{unique()}"

    :telemetry.attach(
      handler,
      [:backend, :repo, :query],
      fn _, _, _, counter -> :counters.add(counter, 1, 1) end,
      counter
    )

    try do
      result = fun.()
      {result, :counters.get(counter, 1)}
    after
      :telemetry.detach(handler)
    end
  end

  # Queries from writers (`:messaging_load_writer`) while `fun` runs, with the time running
  # them and waiting for a connection, in microseconds.
  defp measure_db(fun) do
    counters = :counters.new(3, [:atomics])
    handler = "messaging-load-#{unique()}"

    :telemetry.attach(
      handler,
      [:backend, :repo, :query],
      fn _, measurements, _metadata, counters ->
        if Process.get(:messaging_load_writer) do
          query = to_us(Map.get(measurements, :query_time, 0))
          :counters.add(counters, 1, 1)
          :counters.add(counters, 2, query)
          :counters.add(counters, 3, to_us(Map.get(measurements, :queue_time, 0)))
        end
      end,
      counters
    )

    try do
      result = fun.()

      {result,
       %{
         count: :counters.get(counters, 1),
         query: :counters.get(counters, 2),
         queue: :counters.get(counters, 3)
       }}
    after
      :telemetry.detach(handler)
    end
  end

  defp to_us(native), do: System.convert_time_unit(native, :native, :microsecond)

  # CPU used so far by this VM and by every Postgres process on the machine, in ms.
  defp cpu_ms do
    {beam, _} = :erlang.statistics(:runtime)
    ticks = 100

    postgres =
      Path.wildcard("/proc/[0-9]*/stat")
      |> Enum.flat_map(fn path ->
        case File.read(path) do
          {:ok, stat} ->
            [_, comm, rest] = Regex.run(~r/^\d+ \((.*)\) (.*)$/s, stat)
            fields = String.split(rest)

            if String.starts_with?(comm, "postgres"),
              do: [
                String.to_integer(Enum.at(fields, 11)) + String.to_integer(Enum.at(fields, 12))
              ],
              else: []

          _ ->
            []
        end
      end)
      |> Enum.sum()

    {beam, div(postgres * 1000, ticks)}
  end

  # Measurement

  defp env_sizes(name, default) do
    name
    |> System.get_env(default)
    |> String.split(",", trim: true)
    |> Enum.map(&String.to_integer/1)
  end

  defp report(title, description, header, rows) do
    table =
      [header, Enum.map(header, fn _ -> "---" end) | rows]
      |> Enum.map_join("\n", fn row -> "| " <> Enum.map_join(row, " | ", &to_string/1) <> " |" end)

    section = "## #{title}\n\n#{description}\n\n#{table}\n"
    File.mkdir_p!("tmp")
    File.write!("tmp/messaging_load.md", section <> "\n", [:append])
    IO.puts("\n" <> section)
  end

  defp percentile(values, p) do
    sorted = Enum.sort(values)
    Enum.at(sorted, min(length(sorted) - 1, round(p / 100 * (length(sorted) - 1))))
  end

  defp ms(microseconds), do: Float.round(microseconds / 1000, 1)
  defp now, do: System.monotonic_time(:microsecond)
  defp unique, do: System.unique_integer([:positive])
end
