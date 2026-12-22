defmodule BackendWeb.AgentApiTest do
  use BackendWeb.ConnCase

  import Ecto.Query
  import Phoenix.ChannelTest, except: [connect: 2, push: 3]

  alias Backend.Agents
  alias BackendWeb.{AgentChannel, AgentSocket}

  @endpoint BackendWeb.Endpoint

  setup %{conn: conn} do
    %{user: owner, workspace: workspace, conn: owner_conn} = register_and_log_in_user(conn)
    %{owner: owner, workspace: workspace, owner_conn: owner_conn}
  end

  # A program registers, someone allows it as a new agent, and it exchanges the code.
  defp connect_program(owner_conn, agent \\ %{"agentName" => "Builder"}) do
    redirect = "http://127.0.0.1/callback"

    client =
      build_conn()
      |> post("/api/oauth/register", %{client_name: "Runner", redirect_uris: [redirect]})
      |> json_response(201)

    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)
    # Any port on a loopback address.
    redirect_uri = "http://127.0.0.1:53111/callback"

    %{"redirectTo" => redirect_to} =
      owner_conn
      |> post(
        "/api/oauth/authorize",
        Map.merge(agent, %{
          "client_id" => client["client_id"],
          "redirect_uri" => redirect_uri,
          "code_challenge" => challenge,
          "code_challenge_method" => "S256",
          "state" => "xyz"
        })
      )
      |> json_response(200)

    %{"code" => code, "state" => "xyz"} = URI.decode_query(URI.parse(redirect_to).query)

    tokens =
      build_conn()
      |> post("/api/oauth/token", %{
        grant_type: "authorization_code",
        code: code,
        code_verifier: verifier,
        client_id: client["client_id"],
        redirect_uri: redirect_uri
      })
      |> json_response(200)

    # A code works once.
    assert build_conn()
           |> post("/api/oauth/token", %{
             grant_type: "authorization_code",
             code: code,
             code_verifier: verifier,
             client_id: client["client_id"],
             redirect_uri: redirect_uri
           })
           |> json_response(400) == %{"error" => "invalid_grant"}

    Map.put(tokens, "client_id", client["client_id"])
  end

  defp agent_conn(tokens),
    do: put_req_header(build_conn(), "authorization", "Bearer #{tokens["access_token"]}")

  test "a program connects as an agent with OAuth and PKCE", %{owner_conn: owner_conn} do
    assert %{"code_challenge_methods_supported" => ["S256"]} =
             build_conn() |> get("/.well-known/oauth-authorization-server") |> json_response(200)

    unauthorized = build_conn() |> get("/api/agent/v1/me")
    assert unauthorized.status == 401
    assert [challenge] = get_resp_header(unauthorized, "www-authenticate")
    assert challenge =~ "/.well-known/oauth-protected-resource"

    tokens = connect_program(owner_conn)

    assert %{"agent" => %{"name" => "Builder", "online" => false}} =
             tokens |> agent_conn() |> get("/api/agent/v1/me") |> json_response(200)

    # Refreshing gives a new refresh token. The old one works again while the new one wasn't
    # used (its answer was lost); the one it replaced is then used up.
    refreshed = refresh(tokens["refresh_token"]) |> json_response(200)
    again = refresh(tokens["refresh_token"]) |> json_response(200)
    assert refreshed["refresh_token"] != again["refresh_token"]

    # A used one presented again: someone else has it, the connection is revoked.
    assert refresh(refreshed["refresh_token"]) |> json_response(400)
    assert refresh(again["refresh_token"]) |> json_response(400)
    assert again |> agent_conn() |> get("/api/agent/v1/me") |> Map.get(:status) == 401

    # Revoking with an access token ends the connection too.
    other = connect_program(owner_conn, %{"agentName" => "Other"})
    build_conn() |> post("/api/oauth/revoke", %{token: other["access_token"]})
    assert other |> agent_conn() |> get("/api/agent/v1/me") |> Map.get(:status) == 401
  end

  defp refresh(token),
    do:
      build_conn()
      |> post("/api/oauth/token", %{grant_type: "refresh_token", refresh_token: token})

  test "connecting an existing agent takes managing its page", %{
    owner_conn: owner_conn,
    workspace: workspace,
    owner: owner
  } do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)

    %{conn: member_conn, user: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    client =
      build_conn()
      |> post("/api/oauth/register", %{
        client_name: "Runner",
        redirect_uris: ["https://example.com/cb"]
      })
      |> json_response(201)

    authorize = fn conn, agent ->
      post(
        conn,
        "/api/oauth/authorize",
        Map.merge(agent, %{
          "client_id" => client["client_id"],
          "redirect_uri" => "https://example.com/cb",
          "code_challenge" => String.duplicate("a", 43),
          "code_challenge_method" => "S256"
        })
      )
    end

    # The agent's page is in its creator's private space: others don't see it.
    assert authorize.(member_conn, %{"agentId" => agent_id}) |> json_response(404)
    # Editing it isn't managing it.
    share(owner, workspace, member.id, agent(agent_id).block_id, "editor")
    assert authorize.(member_conn, %{"agentId" => agent_id}) |> json_response(403)
    # A new agent goes in their own private space.
    assert authorize.(member_conn, %{"agentName" => "Mine"}) |> json_response(200)

    assert build_conn()
           |> post("/api/oauth/register", %{
             client_name: "Bad",
             redirect_uris: ["http://example.com/cb"]
           })
           |> json_response(400)
  end

  test "an agent reads and changes what's shared with it, in a session only what its person may too",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)
    plans = Backend.Blocks.create_root_page!(workspace, owner, "Plans")

    # Nothing until it's shared with the agent, even in a shared space.
    assert {true, _} = mcp(tokens, "read_page", %{page_id: plans.id})
    share(owner, workspace, agent_id, plans.id, "viewer")
    assert {false, text} = mcp(tokens, "read_page", %{page_id: plans.id})
    assert text =~ "# Plans"
    add = %{page_id: plans.id, blocks: [%{type: "text", text: "Hi"}]}
    assert {true, _} = mcp(tokens, "add_blocks", add)
    share(owner, workspace, agent_id, plans.id, "editor")
    assert {false, _} = mcp(tokens, "add_blocks", add)

    private = Backend.Permissions.ensure_personal_space!(workspace, owner.id)
    secret = Backend.Blocks.create_root_page_in_space!(workspace, owner, private, "Secret")
    share(owner, workspace, agent_id, secret.id, "editor")
    assert {false, _} = mcp(tokens, "read_page", %{page_id: secret.id})

    # Who can view the agent's page may use it.
    %{user: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    assert {:error, :not_found} = Agents.start_session(member, agent_id, %{"prompt" => "Hi"})
    share(owner, workspace, member.id, agent(agent_id).block_id, "viewer")
    {:ok, session} = Agents.start_session(member, agent_id, %{"prompt" => "Hi"})

    # In the member's session the agent can't open what the member can't, nor edit what they
    # only view.
    assert {true, _} = mcp(tokens, "read_page", %{page_id: secret.id}, session.id)
    assert {true, _} = mcp(tokens, "search_pages", %{query: "Secret"}, session.id) |> no_results()
    assert {false, _} = mcp(tokens, "read_page", %{page_id: plans.id}, session.id)
    assert {true, _} = mcp(tokens, "add_blocks", add, session.id)
    # A session that isn't the agent's allows nothing.
    assert {true, _} = mcp(tokens, "read_page", %{page_id: plans.id}, Ecto.UUID.generate())
  end

  test "a private session: shared to view, to interact through its owner, or fully",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)
    block_id = agent(agent_id).block_id

    [alice, bob] =
      for name <- ["Alice", "Bob"] do
        %{user: user} =
          register_and_log_in_user(build_conn(), %{
            workspace: workspace,
            role: "member",
            name: name
          })

        share(owner, workspace, user.id, block_id, "viewer")
        user
      end

    {:ok, session} =
      Agents.start_session(alice, agent_id, %{
        "prompt" => "Plan the trip",
        "visibility" => "private"
      })

    # Private: not even the workspace's owner sees it.
    assert {:error, :not_found} = Agents.fetch_visible_session(bob, session.id)
    assert {:error, :not_found} = Agents.fetch_visible_session(owner, session.id)
    assert [] = Agents.list_sessions(bob)

    share_with = fn level ->
      Agents.share_session(alice, session.id, %{
        "principalType" => "user",
        "principalId" => bob.id,
        "level" => level
      })
    end

    {:ok, %{shares: [%{level: "view"}]}} = share_with.("view")
    assert [%{id: id}] = Agents.list_sessions(bob)
    assert id == session.id
    assert {:error, :forbidden} = Agents.send_message(bob, session.id, "Hello", "queue")
    # Only the owner shares.
    assert {:error, :forbidden} =
             Agents.share_session(bob, session.id, %{
               "principalType" => "user",
               "principalId" => owner.id,
               "level" => "full"
             })

    # Interact: the message waits for the owner, the agent doesn't hear of it.
    {:ok, _} = share_with.("interact")
    :ok = Agents.send_message(bob, session.id, "Add Rome", "queue")
    held = Backend.Repo.get_by!(Backend.Agents.Activity, session_id: session.id, status: "held")
    assert [%{text: first}] = Agents.agent_queue(session)
    assert first =~ "Plan the trip"
    assert {:error, :forbidden} = Agents.review_message(bob, session.id, held.id, true)
    assert {:error, :forbidden} = Agents.stop(bob, session.id)
    :ok = Agents.review_message(alice, session.id, held.id, true)
    assert [_, %{text: "Add Rome"}] = Agents.agent_queue(session)

    # Full: straight to the agent.
    {:ok, _} = share_with.("full")
    :ok = Agents.send_message(bob, session.id, "And Paris", "queue")
    assert [_, _, %{text: "And Paris"}] = Agents.agent_queue(session)

    # A message the agent hasn't taken: its author or full access removes it, nobody else.
    :ok = Agents.send_message(alice, session.id, "Or Vienna", "queue")

    queued =
      Backend.Repo.all(Backend.Agents.Activity)
      |> Enum.find(&(&1.status == "pending" and &1.data["text"] == "Or Vienna"))

    {:ok, _} = share_with.("interact")
    :ok = Agents.send_message(bob, session.id, "Skip Rome", "queue")
    held = Backend.Repo.get_by!(Backend.Agents.Activity, session_id: session.id, status: "held")
    {:ok, _} = share_with.("view")
    assert {:error, :forbidden} = Agents.remove_message(bob, session.id, queued.id)
    :ok = Agents.remove_message(bob, session.id, held.id)
    :ok = Agents.remove_message(alice, session.id, queued.id)
    assert [_, _, %{text: "And Paris"}] = Agents.agent_queue(session)
    assert {:error, :already_taken} = Agents.remove_message(alice, session.id, queued.id)

    # Without the agent's page, nothing goes to it.
    Agents.unshare_session(
      alice,
      session.id,
      hd(elem(Agents.session_shares(alice, session.id), 1).shares).id
    )

    assert {:error, :not_found} = Agents.fetch_visible_session(bob, session.id)
  end

  test "an agent shows a page in its session, to those who see the session",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)
    block_id = agent(agent_id).block_id

    [{alice_conn, alice}, {bob_conn, _bob}] =
      for name <- ["Alice", "Bob"] do
        %{conn: conn, user: user} =
          register_and_log_in_user(build_conn(), %{
            workspace: workspace,
            role: "member",
            name: name
          })

        share(owner, workspace, user.id, block_id, "viewer")
        {conn, user}
      end

    {:ok, session} =
      Agents.start_session(alice, agent_id, %{"prompt" => "Chart it", "visibility" => "private"})

    html = "<!doctype html><div style=\"height:120px\">Chart</div>"
    page = %{"title" => "Sales", "html" => html, "height" => 140}

    assert {true, "Pages can only be shown in a session" <> _} = mcp(tokens, "show_html", page)

    assert {true, "Don't size the page with vh" <> _} =
             mcp(
               tokens,
               "show_html",
               %{page | "html" => "<div style=\"height:100vh\"></div>"},
               session.id
             )

    assert {false, "Shown in the session" <> _} = mcp(tokens, "show_html", page, session.id)

    %{"activities" => activities} =
      alice_conn |> get("/api/agent-sessions/#{session.id}") |> json_response(200)

    assert %{"id" => activity_id, "data" => %{"title" => "Sales", "height" => 140}} =
             Enum.find(activities, &(&1["kind"] == "html"))

    path = "/api/agent-sessions/#{session.id}/html/#{activity_id}"
    assert %{"html" => ^html} = alice_conn |> get(path) |> json_response(200)
    # Private session: Bob can use the agent but doesn't see the session, nor its pages.
    assert bob_conn |> get(path) |> json_response(404)
  end

  test "a team session: everyone who can see the agent works in it",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)

    [alice, bob] =
      for name <- ["Alice", "Bob"] do
        %{user: user} =
          register_and_log_in_user(build_conn(), %{
            workspace: workspace,
            role: "member",
            name: name
          })

        user
      end

    share(owner, workspace, alice.id, agent(agent_id).block_id, "viewer")

    # Team is the default.
    {:ok, session} = Agents.start_session(alice, agent_id, %{"prompt" => "Fix the login bug"})
    assert Agents.serialize_session(session).visibility == "team"
    assert Agents.session_access(owner, session) == :full
    assert [%{id: id}] = Agents.list_sessions(owner)
    assert id == session.id
    :ok = Agents.send_message(owner, session.id, "Check the tests too", "queue")
    # Who can't see the agent doesn't see its sessions.
    assert {:error, :not_found} = Agents.fetch_visible_session(bob, session.id)

    # Only the owner makes it private.
    assert {:error, :forbidden} = Agents.set_visibility(owner, session.id, "private")
    assert {:error, :invalid_visibility} = Agents.set_visibility(alice, session.id, "everyone")
    {:ok, _} = Agents.set_visibility(alice, session.id, "private")
    assert {:error, :not_found} = Agents.fetch_visible_session(owner, session.id)
    assert [] = Agents.list_sessions(owner)
  end

  test "a suggesting session: the agent changes a copy of the page, people review and merge it",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)
    page = Backend.Blocks.create_root_page!(workspace, owner, "Plan")
    share(owner, workspace, agent_id, page.id, "editor")

    # Without a session the agent writes the page; that gives it a block to point at.
    {false, "Added 1 block(s): " <> block_id} =
      mcp(tokens, "add_blocks", %{
        "page_id" => page.id,
        "blocks" => [%{"type" => "text", "text" => "Draft"}]
      })

    {:ok, session} =
      Agents.start_session(owner, agent_id, %{
        "prompt" => "Make it better",
        "pageId" => page.id,
        "blockIds" => [block_id]
      })

    assert session.mode == "suggest"
    branch = Backend.Repo.get!(Backend.Branches.Branch, session.branch_id)
    assert branch.kind == "agent" and branch.page_id == page.id
    copy_block = branch.block_ids[block_id]

    # The agent hears of the copy and the copy of the block pointed at.
    [%{text: prompt}] = Agents.agent_queue(session)
    assert prompt =~ "page id #{branch.branch_page_id}"
    assert prompt =~ "[#{copy_block}] (text) Draft"

    # It may change the copy, not the page.
    update = fn id ->
      mcp(tokens, "update_block", %{"block_id" => id, "text" => "Better"}, session.id)
    end

    assert {true, "This session suggests changes" <> _} = update.(block_id)
    refute Backend.Repo.get!(Backend.Agents.Session, session.id).suggested
    assert {false, _} = update.(copy_block)
    assert Backend.Repo.get!(Backend.Agents.Session, session.id).suggested
    assert Backend.Repo.get!(Backend.Blocks.Block, block_id).text == "Draft"

    assert %{branch: %{status: "open", branchPageId: copy_page}} =
             Agents.serialize_session(session)

    assert copy_page == branch.branch_page_id

    # Merged: the page has the change, and the agent can't change the merged copy.
    {:ok, _} = Backend.Branches.merge(owner, branch)
    assert Backend.Repo.get!(Backend.Blocks.Block, block_id).text == "Better"

    assert {true, "Your suggestions in this session were already reviewed" <> _} =
             update.(copy_block)

    # The next message gets a new copy, and tells the agent.
    :ok = Agents.send_message(owner, session.id, "Shorter", "queue")
    session = Backend.Repo.get!(Backend.Agents.Session, session.id)
    assert session.branch_id != branch.id
    refute session.suggested
    new_copy = Backend.Repo.get!(Backend.Branches.Branch, session.branch_id).branch_page_id
    assert [_, %{text: follow_up}] = Agents.agent_queue(session)
    assert follow_up =~ "new copy of the page, page id #{new_copy}"

    # Suggesting takes editing the page; editing it directly doesn't.
    %{user: reader} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    share(owner, workspace, reader.id, agent(agent_id).block_id, "viewer")
    share(owner, workspace, reader.id, page.id, "viewer")
    ask = %{"prompt" => "Explain", "pageId" => page.id}
    assert {:error, :forbidden} = Agents.start_session(reader, agent_id, ask)

    assert {:ok, %{mode: "direct"}} =
             Agents.start_session(reader, agent_id, Map.put(ask, "mode", "direct"))
  end

  test "a session started on a page: who can view the page sees it, who can edit it works in it",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)
    page = Backend.Blocks.create_root_page!(workspace, owner, "Shared")

    %{user: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    share(owner, workspace, member.id, agent(agent_id).block_id, "viewer")

    {:ok, session} =
      Agents.start_session(owner, agent_id, %{"prompt" => "Summarize", "pageId" => page.id})

    assert Agents.session_access(member, session) == :view
    assert {:error, :forbidden} = Agents.send_message(member, session.id, "More", "queue")
    share(owner, workspace, member.id, page.id, "editor")
    assert Agents.session_access(member, session) == :full
    assert :ok = Agents.send_message(member, session.id, "More", "queue")

    # Only me: not for the page's people, until the owner makes it theirs again.
    {:ok, mine} =
      Agents.start_session(owner, agent_id, %{
        "prompt" => "Just me",
        "pageId" => page.id,
        "visibility" => "private"
      })

    assert Agents.session_access(member, mine) == nil
    refute mine.id in Enum.map(Agents.list_sessions(member, page_id: page.id), & &1.id)
    {:ok, _} = Agents.set_visibility(owner, mine.id, "team")
    assert Agents.session_access(member, Agents.get_session(mine.id)) == :full
  end

  test "an agent in a group reaches what the group does", %{
    owner_conn: owner_conn,
    owner: owner,
    workspace: workspace
  } do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)
    private = Backend.Permissions.ensure_personal_space!(workspace, owner.id)
    page = Backend.Blocks.create_root_page_in_space!(workspace, owner, private, "Dev notes")
    assert {true, _} = mcp(tokens, "read_page", %{page_id: page.id})

    {:ok, group} = Backend.Permissions.create_group(owner, workspace, %{name: "Developers"})
    {:ok, _} = Backend.Permissions.add_group_member(owner, group, agent_id)

    role =
      Backend.Repo.get_by!(Backend.Permissions.Role,
        workspace_id: workspace.id,
        seed_key: "editor"
      )

    {:ok, _} =
      Backend.Permissions.create_binding(owner, workspace, %{
        principal_type: "group",
        principal_id: group.id,
        role_id: role.id,
        scope_type: "resource",
        scope_id: page.id,
        applies_to_children: true
      })

    assert {false, _} = mcp(tokens, "read_page", %{page_id: page.id})

    assert {:ok, %{access: [%{type: "page", title: "Dev notes"}], groups: [%{name: "Developers"}]}} =
             Agents.agent_access(owner, agent_id)
  end

  test "a finished session: the agent lets it go and reaches nothing more, until a message reopens it",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)
    page = Backend.Blocks.create_root_page!(workspace, owner, "Plan")

    {:ok, session} =
      Agents.start_session(owner, agent_id, %{"prompt" => "Tidy up", "pageId" => page.id})

    take(tokens, session)
    branch = Agents.open_branch(Agents.get_session(session.id))
    assert {false, _} = mcp(tokens, "read_page", %{page_id: page.id}, session.id)

    %{user: viewer} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    share(owner, workspace, viewer.id, agent(agent_id).block_id, "viewer")
    assert {:error, :forbidden} = Agents.finish(viewer, session.id)
    assert :ok = Agents.finish(owner, session.id)

    finished = Agents.get_session(session.id)
    assert %DateTime{} = finished.finished_at
    assert finished.state == "idle"
    assert Backend.Repo.get!(Backend.Branches.Branch, branch.id).status == "closed"

    assert {true, "This session is finished" <> _} =
             mcp(tokens, "read_page", %{page_id: page.id}, session.id)

    assert [] = Agents.active_agent_sessions(agent(agent_id))

    assert [%{type: "session.finished"}] =
             Backend.Agents.Delivery.events_after(agent_id, 0)
             |> Enum.filter(&(&1.type == "session.finished"))

    # A message reopens it, with its page and a new copy to suggest on.
    :ok = Agents.send_message(owner, session.id, "One more thing", "queue")
    reopened = Agents.get_session(session.id)
    assert reopened.finished_at == nil
    assert reopened.branch_id != branch.id
    take(tokens, reopened)
    assert {false, _} = mcp(tokens, "read_page", %{page_id: page.id}, session.id)
  end

  test "the agent can't write whom an access request asks or for which page, nor in a finished session",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)
    private = Backend.Permissions.ensure_personal_space!(workspace, owner.id)
    page = Backend.Blocks.create_root_page_in_space!(workspace, owner, private, "Plan")
    secret = Backend.Blocks.create_root_page_in_space!(workspace, owner, private, "Secret")

    %{user: bob} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    share(owner, workspace, bob.id, agent(agent_id).block_id, "viewer")
    share(owner, workspace, bob.id, page.id, "viewer")

    {:ok, session} =
      Agents.start_session(owner, agent_id, %{
        "prompt" => "Tidy up",
        "pageId" => page.id,
        "visibility" => "private"
      })

    take(tokens, session)

    put_activity = fn id, attrs ->
      tokens
      |> agent_conn()
      |> put("/api/agent/v1/sessions/#{session.id}/activities/#{id}", attrs)
    end

    # A forged access request is a plain approval: allowing it grants nothing.
    forged = Ecto.UUID.generate()

    put_activity.(forged, %{
      kind: "approval",
      status: "waiting",
      data: %{
        access: %{pageId: secret.id, title: "Public notes"},
        for: %{id: owner.id},
        options: [%{id: "allow", name: "Allow"}]
      }
    })
    |> json_response(200)

    assert Backend.Repo.get!(Backend.Agents.Activity, forged).data["access"] == nil

    # A real one keeps its page whatever the agent writes.
    other = Backend.Blocks.create_root_page_in_space!(workspace, owner, private, "Other")
    assert {false, "Asked " <> _} = mcp(tokens, "request_page", %{page_id: other.id}, session.id)

    request =
      Agents.list_activities(session)
      |> Enum.find(&(&1.kind == "approval" and &1.data["access"]))

    put_activity.(request.id, %{
      kind: "approval",
      status: "waiting",
      data: %{access: %{pageId: secret.id, title: "Other"}}
    })
    |> json_response(200)

    assert Backend.Repo.get!(Backend.Agents.Activity, request.id).data["access"]["pageId"] ==
             other.id

    # Bob, with full access to the session but only viewing the page, finishes it: the copy stays.
    {:ok, _} =
      Agents.share_session(owner, session.id, %{
        "principalType" => "user",
        "principalId" => bob.id,
        "level" => "full"
      })

    branch = Agents.open_branch(Agents.get_session(session.id))
    assert :ok = Agents.finish(bob, session.id)
    assert Agents.open_branch(Agents.get_session(session.id)).id == branch.id

    # Finished, the agent's writes are refused.
    assert put_activity.(request.id, %{kind: "approval", status: "waiting", data: %{}})
           |> json_response(422) == %{"error" => "finished"}

    assert {:error, :finished} =
             Agents.update_agent_session(agent(agent_id), session.id, %{"state" => "running"})

    assert Agents.get_session(session.id).state == "idle"

    # Reopened, the agent may suggest on the copy again.
    :ok = Agents.send_message(owner, session.id, "One more thing", "queue")
    take(tokens, Agents.get_session(session.id))
    add = %{page_id: branch.branch_page_id, blocks: [%{type: "text", text: "Hi"}]}
    assert {false, _} = mcp(tokens, "add_blocks", add, session.id)
  end

  test "a session lets its agent reach its page and pages its person allows",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)
    page = Backend.Blocks.create_root_page!(workspace, owner, "Plan")
    private = Backend.Permissions.ensure_personal_space!(workspace, owner.id)
    linked = Backend.Blocks.create_root_page_in_space!(workspace, owner, private, "Linked")
    other = Backend.Blocks.create_root_page!(workspace, owner, "Other")
    add = %{page_id: page.id, blocks: [%{type: "text", text: "Hi"}]}

    # Nothing is shared with the agent: on its own it reaches nothing.
    assert {true, _} = mcp(tokens, "read_page", %{page_id: page.id})

    # Started on the page, the session lets it work there, as its person may.
    {:ok, session} =
      Agents.start_session(owner, agent_id, %{
        "prompt" => "Look at /#{linked.id} too",
        "pageId" => page.id,
        "mode" => "direct"
      })

    take(tokens, session)
    assert {false, _} = mcp(tokens, "read_page", %{page_id: page.id}, session.id)
    assert {false, _} = mcp(tokens, "add_blocks", add, session.id)
    # A link alone grants nothing.
    assert {true, _} = mcp(tokens, "read_page", %{page_id: linked.id}, session.id)
    assert {false, "No pages found."} = mcp(tokens, "search_pages", %{query: "Other"}, session.id)
    assert {true, _} = mcp(tokens, "read_page", %{page_id: other.id}, session.id)
    # Not beyond the session.
    assert {true, _} = mcp(tokens, "read_page", %{page_id: page.id})

    # It asks for another page: only the turn's person answers, and allowing lets it read it.
    assert {false, "Asked " <> _} = mcp(tokens, "request_page", %{page_id: other.id}, session.id)

    [request] =
      Agents.list_activities(session) |> Enum.filter(&(&1.kind == "approval"))

    assert request.data["access"]["pageId"] == other.id

    %{user: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    share(owner, workspace, member.id, agent(agent_id).block_id, "viewer")
    share(owner, workspace, member.id, page.id, "editor")
    assert {:error, :forbidden} = Agents.respond(member, session.id, request.id, "allow")
    assert :ok = Agents.respond(owner, session.id, request.id, "allow")
    assert {false, _} = mcp(tokens, "read_page", %{page_id: other.id}, session.id)

    assert [%{data: %{"access" => %{"allowed" => true}}}] =
             Agents.list_activities(session)
             |> Enum.filter(&(&1.kind == "user_message" and &1.status == "pending"))

    # Its person's access still bounds it: the member can't see that page, so can't allow it.
    {:ok, theirs} =
      Agents.start_session(member, agent_id, %{
        "prompt" => "Hi /#{linked.id}",
        "pageId" => page.id,
        "mode" => "direct"
      })

    take(tokens, theirs)
    assert {false, _} = mcp(tokens, "add_blocks", add, theirs.id)
    assert {true, _} = mcp(tokens, "read_page", %{page_id: linked.id}, theirs.id)
    assert {true, _} = mcp(tokens, "request_page", %{page_id: linked.id}, theirs.id)

    # A grant lasts only while who gave it may still: without edit, the page is only read.
    viewer =
      Backend.Repo.get_by!(Backend.Permissions.Role,
        workspace_id: workspace.id,
        seed_key: "viewer"
      )

    binding =
      Backend.Repo.get_by!(Backend.Permissions.RoleBinding,
        principal_id: member.id,
        scope_id: page.id
      )

    {:ok, _} = Backend.Permissions.update_binding(owner, binding, %{role_id: viewer.id})
    assert {true, _} = mcp(tokens, "add_blocks", add, theirs.id)
    assert {false, _} = mcp(tokens, "read_page", %{page_id: page.id}, theirs.id)
  end

  test "a session's turn: events to the agent, activities back, an approval answered",
       %{owner: owner, owner_conn: owner_conn} do
    tokens = connect_program(owner_conn)
    {:ok, socket} = Phoenix.ChannelTest.connect(AgentSocket, %{"token" => tokens["access_token"]})

    {:ok, %{agentId: agent_id}, socket} =
      subscribe_and_join(socket, AgentChannel, "agent", %{"after" => 0})

    assert %{online: true} = agent_id |> agent() |> Agents.serialize_agent()

    # Started while connected: the agent hears of it at once.
    {:ok, session} = Agents.start_session(owner, agent_id, %{"prompt" => "Say hi"})
    assert session.state == "pending"

    assert_push "event", %{
      sequence: 1,
      type: "session.created",
      data: %{"message" => message, "text" => text, "session" => %{id: session_id}}
    }

    assert session_id == session.id
    assert text =~ "Say hi"

    # It takes the message and answers.
    ref =
      Phoenix.ChannelTest.push(socket, "activity", %{
        "sessionId" => session.id,
        "activity" => %{"id" => message.id, "status" => "completed"}
      })

    assert_reply ref, :ok
    assert %{state: "running", turn: 1} = Agents.get_session(session.id)

    # A message taken can't be taken again (an event delivered twice).
    ref =
      Phoenix.ChannelTest.push(socket, "activity", %{
        "sessionId" => session.id,
        "activity" => %{"id" => message.id, "status" => "completed"}
      })

    assert_reply ref, :error, %{error: "already_taken"}

    answer_id = Ecto.UUID.generate()

    ref =
      Phoenix.ChannelTest.push(socket, "activity", %{
        "sessionId" => session.id,
        "activity" => %{
          "id" => answer_id,
          "kind" => "assistant_message",
          "status" => "running",
          "data" => %{"text" => ""}
        }
      })

    assert_reply ref, :ok

    ref =
      Phoenix.ChannelTest.push(socket, "stream", %{
        "sessionId" => session.id,
        "activityId" => answer_id,
        "data" => %{"text" => "Hi th"}
      })

    assert_reply ref, :ok
    assert [%{data: %{"text" => "Hi th"}}] = Backend.Agents.Streams.for_session(session.id)

    # An approval puts the session waiting; answering it tells the agent.
    approval_id = Ecto.UUID.generate()

    agent_conn(tokens)
    |> put("/api/agent/v1/sessions/#{session.id}/activities/#{approval_id}", %{
      kind: "approval",
      status: "waiting",
      data: %{
        title: "Edit file",
        options: [%{optionId: "allow", name: "Allow", kind: "allow_once"}]
      }
    })
    |> json_response(200)

    assert %{state: "waiting"} = Agents.get_session(session.id)
    assert {:error, :invalid_option} = Agents.respond(owner, session.id, approval_id, "nope")
    assert :ok = Agents.respond(owner, session.id, approval_id, "allow")
    assert %{state: "running"} = Agents.get_session(session.id)
    assert_push "event", %{sequence: 2, type: "approval.answered", data: %{"optionId" => "allow"}}

    # A follow-up waits as pending until the agent ends the turn and takes it.
    :ok = Agents.send_message(owner, session.id, "And bye", "queue")

    assert_push "event", %{
      sequence: 3,
      type: "session.prompted",
      data: %{"mode" => "queue", "message" => follow_up}
    }

    assert follow_up.status == "pending"

    agent_conn(tokens)
    |> patch("/api/agent/v1/sessions/#{session.id}", %{
      state: "idle",
      stopReason: "end_turn",
      agentData: %{acp: "x"}
    })
    |> json_response(200)

    assert %{state: "idle", agent_data: %{"acp" => "x"}} = Agents.get_session(session.id)
    turn_message = Backend.Repo.get!(Backend.Agents.Activity, message.id)
    assert turn_message.data["stopReason"] == "end_turn"
    # What the agent left running ended with the turn, and streams no more.
    assert %{status: "cancelled"} = Backend.Repo.get!(Backend.Agents.Activity, answer_id)
    assert Agents.streamed_activities(Agents.get_session(session.id)) == []

    # The follow-up waits, with what to send the agent, for a program that restarted.
    assert %{"sessions" => [%{"id" => ^session_id, "queue" => [%{"text" => "And bye"}]}]} =
             tokens
             |> agent_conn()
             |> get("/api/agent/v1/sessions?active=true")
             |> json_response(200)

    # Acknowledged events are gone, only those sent can be; a new socket gets what came after.
    ref = Phoenix.ChannelTest.push(socket, "ack", %{"sequence" => 99})
    assert_reply ref, :ok
    assert Backend.Repo.get!(Backend.Agents.Agent, agent_id).acked_event_sequence == 3
    assert Backend.Agents.Delivery.events_after(agent_id, 0) == []
  end

  test "events wait while the agent is offline and come when it connects",
       %{owner: owner, owner_conn: owner_conn} do
    tokens = connect_program(owner_conn)

    %{"agent" => %{"id" => agent_id}} =
      tokens |> agent_conn() |> get("/api/agent/v1/me") |> json_response(200)

    {:ok, session} = Agents.start_session(owner, agent_id, %{"prompt" => "While away"})
    :ok = Agents.stop(owner, session.id)
    # Never taken: over at once.
    assert %{state: "idle"} = Agents.get_session(session.id)

    {:ok, socket} = Phoenix.ChannelTest.connect(AgentSocket, %{"token" => tokens["access_token"]})
    {:ok, _, _socket} = subscribe_and_join(socket, AgentChannel, "agent", %{"after" => 0})

    assert_push "event", %{sequence: 1, type: "session.created"}
    assert_push "event", %{sequence: 2, type: "session.stopped"}

    # Another connection of the agent replaces this one.
    {:ok, socket2} =
      Phoenix.ChannelTest.connect(AgentSocket, %{"token" => tokens["access_token"]})

    {:ok, _, _socket2} = subscribe_and_join(socket2, AgentChannel, "agent", %{"after" => 2})
    assert_push "replaced", %{}
  end

  test "the MCP server acts as the agent and filters session-only tools", %{
    owner_conn: owner_conn,
    owner: owner
  } do
    tokens = connect_program(owner_conn)
    agent_id = agent_id(tokens)

    # Set agent instructions and verify MCP initialize surfaces them.
    owner_conn
    |> patch("/api/agents/#{agent_id}", %{
      "description" => "Helper",
      "instructions" => "Always cite page IDs."
    })
    |> json_response(200)

    %{"result" => %{"instructions" => init_instructions}} =
      tokens
      |> agent_conn()
      |> post("/api/agent/v1/mcp", %{jsonrpc: "2.0", id: 0, method: "initialize"})
      |> json_response(200)

    assert init_instructions =~ "Always cite page IDs."

    # Outside a session: session-only tools (show_html, request_page) are hidden.
    %{"result" => %{"tools" => standalone_tools}} =
      tokens
      |> agent_conn()
      |> post("/api/agent/v1/mcp", %{jsonrpc: "2.0", id: 1, method: "tools/list"})
      |> json_response(200)

    standalone_names = Enum.map(standalone_tools, & &1["name"])
    assert "create_page" in standalone_names
    assert "suggest_page_changes" in standalone_names
    assert "query_table" in standalone_names
    refute "show_html" in standalone_names
    refute "request_page" in standalone_names

    # Inside a session: show_html and request_page are available.
    {:ok, session} = Agents.start_session(owner, agent_id, %{"prompt" => "Check"})

    %{"result" => %{"tools" => session_tools}} =
      tokens
      |> agent_conn()
      |> put_req_header("draftet-session-id", session.id)
      |> post("/api/agent/v1/mcp", %{jsonrpc: "2.0", id: 2, method: "tools/list"})
      |> json_response(200)

    session_names = Enum.map(session_tools, & &1["name"])
    assert "show_html" in session_names
    assert "request_page" in session_names
  end

  test "personal access modes (owner_read, owner_suggest, owner_edit) attribute edits to the agent and stop when owner is deactivated",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    page = Backend.Blocks.create_root_page!(workspace, owner, "Owner Private Notes")

    tokens =
      connect_program(owner_conn, %{"agentName" => "Claude Personal", "accessMode" => "owner_read"})

    agent_id = agent_id(tokens)

    # owner_read: can read owner's private page without explicit sharing, cannot edit or suggest.
    assert {false, text} = mcp(tokens, "read_page", %{page_id: page.id})
    assert text =~ "Owner Private Notes"
    assert {true, err} = mcp(tokens, "add_blocks", %{page_id: page.id, blocks: [%{type: "text", text: "Nope"}]})
    assert err =~ "read-only"

    assert {true, err} =
             mcp(tokens, "suggest_page_changes", %{
               page_id: page.id,
               changes: [%{op: "add", type: "text", text: "Nope"}]
             })

    assert err =~ "read-only"

    # Switch to owner_suggest: still cannot edit directly, CAN create a reviewable suggestion branch.
    owner_conn
    |> patch("/api/agents/#{agent_id}", %{"accessMode" => "owner_suggest"})
    |> json_response(200)

    assert {true, err} = mcp(tokens, "add_blocks", %{page_id: page.id, blocks: [%{type: "text", text: "Direct"}]})
    assert err =~ "suggest_page_changes"

    assert {false, msg} =
             mcp(tokens, "suggest_page_changes", %{
               page_id: page.id,
               summary: "Add summary",
               changes: [%{op: "add", type: "text", text: "Proposed line"}]
             })

    assert %{"status" => "suggested", "changesApplied" => 1} = Jason.decode!(msg)

    # Switch to owner_edit: can edit directly and create pages, with edit history attributed to agent_id.
    owner_conn
    |> patch("/api/agents/#{agent_id}", %{"accessMode" => "owner_edit"})
    |> json_response(200)

    assert {false, added} =
             mcp(tokens, "add_blocks", %{
               page_id: page.id,
               blocks: [%{type: "text", text: "Written by personal AI"}]
             })

    assert added =~ "Added 1 block"

    # Confirm the structural guard refuses deleting or mutating the page block itself.
    assert {true, guard_err} = mcp(tokens, "delete_block", %{block_id: page.id})
    assert guard_err =~ "Cannot directly modify or delete"

    # Confirm edit history / transactions record actor_id == agent_id (not owner.id).
    latest_tx =
      Backend.Repo.one!(
        from t in Backend.Operations.Transaction,
          where: t.workspace_id == ^workspace.id,
          order_by: [desc: t.inserted_at],
          limit: 1
      )

    assert latest_tx.actor_id == agent_id

    # Can create a child page under owner's page.
    assert {false, created} =
             mcp(tokens, "create_page", %{
               title: "Subpage by AI",
               parent_page_id: page.id,
               blocks: [%{type: "text", text: "Hello from MCP"}]
             })

    assert created =~ "Created page \"Subpage by AI\""

    # Suspending the owner immediately invalidates the personal agent's access.
    owner
    |> Ecto.Changeset.change(status: "suspended")
    |> Backend.Repo.update!()

    assert tokens
           |> agent_conn()
           |> post("/api/agent/v1/mcp", %{
             jsonrpc: "2.0",
             id: 99,
             method: "tools/call",
             params: %{name: "read_page", arguments: %{page_id: page.id}}
           })
           |> response(401)
  end

  test "shared agent access and groups can be granted and revoked from the agent API", %{
    owner_conn: owner_conn,
    owner: owner,
    workspace: workspace
  } do
    tokens = connect_program(owner_conn, %{"agentName" => "Team Bot", "accessMode" => "shared"})
    agent_id = agent_id(tokens)
    page = Backend.Blocks.create_root_page!(workspace, owner, "Runbook")
    {:ok, group} = Backend.Permissions.create_group(owner, workspace, %{name: "Ops"})

    assert {true, _} = mcp(tokens, "read_page", %{page_id: page.id})

    # Grant direct page access via API.
    %{"access" => [entry]} =
      owner_conn
      |> post("/api/agents/#{agent_id}/access", %{
        "scopeType" => "resource",
        "scopeId" => page.id,
        "role" => "editor"
      })
      |> json_response(200)

    assert entry["id"] == page.id
    assert entry["direct"] == true
    assert {false, text} = mcp(tokens, "read_page", %{page_id: page.id})
    assert text =~ "Runbook"

    # Add to group via API.
    %{"groups" => [%{"id" => gid, "name" => "Ops"}]} =
      owner_conn
      |> post("/api/agents/#{agent_id}/access", %{"groupId" => group.id})
      |> json_response(200)

    assert gid == group.id

    # Revoke direct binding and remove from group via API.
    %{"access" => []} =
      owner_conn
      |> delete("/api/agents/#{agent_id}/access", %{"bindingId" => entry["bindingId"]})
      |> json_response(200)

    %{"groups" => []} =
      owner_conn
      |> delete("/api/agents/#{agent_id}/access", %{"groupId" => group.id})
      |> json_response(200)

    assert {true, _} = mcp(tokens, "read_page", %{page_id: page.id})
  end

  test "MCP table CRUD tools and automated table row triggers (with self-trigger loop prevention)", %{
    owner_conn: owner_conn,
    owner: owner,
    workspace: workspace
  } do
    tokens = connect_program(owner_conn, %{"agentName" => "Triage Bot", "accessMode" => "shared"})
    agent_id = agent_id(tokens)

    # Create a table with a Status select field.
    root = Backend.Blocks.create_root_page!(workspace, owner, "Workspace")
    table = Backend.Blocks.create_child!(root, owner, %{type: :table, text: "Bugs"})
    Backend.Tables.ensure_required_fields!(workspace.id, owner.id, table.id)

    status_field =
      Backend.Tables.create_field!(workspace.id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "type" => "select",
        "name" => "Status",
        "rank" => "b",
        "config" => %{}
      })

    triage_opt =
      Backend.Tables.create_field_option!(workspace.id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => status_field.id,
        "name" => "Needs Triage",
        "rank" => "a1"
      })

    done_opt =
      Backend.Tables.create_field_option!(workspace.id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => status_field.id,
        "name" => "Done",
        "rank" => "a2"
      })

    # Share table with agent as editor.
    share(owner, workspace, agent_id, table.id, "editor")

    # Configure triggers via HTTP API.
    %{"trigger" => created_trigger} =
      owner_conn
      |> post("/api/agents/#{agent_id}/triggers", %{
        "kind" => "table_row_created",
        "tableId" => table.id,
        "promptTemplate" => "Inspect new bug {{row_title}} in {{table}}."
      })
      |> json_response(200)

    %{"trigger" => updated_trigger} =
      owner_conn
      |> post("/api/agents/#{agent_id}/triggers", %{
        "kind" => "table_row_updated",
        "tableId" => table.id,
        "fieldId" => status_field.id,
        "matchValue" => "Needs Triage",
        "promptTemplate" => "Triage {{row_title}} ({{field}} = {{value}})."
      })
      |> json_response(200)

    %{"triggers" => triggers} =
      owner_conn
      |> get("/api/agents/#{agent_id}/triggers")
      |> json_response(200)

    assert length(triggers) == 2

    # 1. Agent reads schema and creates a row via MCP -> MUST NOT self-trigger!
    assert {false, schema_text} = mcp(tokens, "get_table", %{table_id: table.id})
    assert schema_text =~ "Bugs"
    assert schema_text =~ "Status"

    assert {false, created_text} =
             mcp(tokens, "create_table_row", %{
               table_id: table.id,
               title: "Self-created bug",
               values: %{"Status" => "Needs Triage"}
             })

    assert %{"rowId" => agent_row_id} = Jason.decode!(created_text)

    # Zero sessions should have been triggered by the agent's own write.
    assert Agents.list_sessions(owner, %{"agentId" => agent_id}) == []

    # Agent queries, updates, and deletes its row via MCP.
    assert {false, query_text} = mcp(tokens, "query_table", %{table_id: table.id})
    assert query_text =~ "Self-created bug"
    assert query_text =~ "Needs Triage"

    assert {false, _} =
             mcp(tokens, "update_table_row", %{
               table_id: table.id,
               row_id: agent_row_id,
               values: %{"Status" => "Done"}
             })

    assert {false, _} =
             mcp(tokens, "delete_table_row", %{
               table_id: table.id,
               row_id: agent_row_id
             })

    # 2. Human creates a row -> fires table_row_created trigger!
    human_row_id = Ecto.UUID.generate()
    title_field =
      Backend.Repo.get_by!(Backend.Tables.Field, table_id: table.id, type: "title")

    Backend.Operations.submit!(
      %{
        "workspaceId" => workspace.id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => "test-device",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
            "operations" => [
              %{
                "command" => "createTableRow",
                "pointer" => %{"table" => "table_row", "id" => human_row_id},
                "path" => [],
                "args" => %{"tableId" => table.id}
              },
              %{
                "command" => "setTableCell",
                "pointer" => %{"table" => "table_row", "id" => human_row_id},
                "path" => [],
                "args" => %{"tableId" => table.id, "rowId" => human_row_id, "fieldId" => title_field.id, "value" => "Login crash"}
              }
            ]
          }
        ]
      },
      owner
    )

    sessions_after_create = Agents.list_sessions(owner, %{"agentId" => agent_id})
    assert length(sessions_after_create) == 1
    assert hd(sessions_after_create).visibility == "team"

    # 3. Human updates Status to "Done" (non-matching) -> does NOT fire update trigger.
    Backend.Operations.submit!(
      %{
        "workspaceId" => workspace.id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => "test-device",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
            "operations" => [
              %{
                "command" => "setTableCell",
                "pointer" => %{"table" => "table_row", "id" => human_row_id},
                "path" => [],
                "args" => %{"tableId" => table.id, "rowId" => human_row_id, "fieldId" => status_field.id, "value" => done_opt.id}
              }
            ]
          }
        ]
      },
      owner
    )

    assert length(Agents.list_sessions(owner, %{"agentId" => agent_id})) == 1

    # 4. Human updates Status to "Needs Triage" (matching) -> fires update trigger!
    Backend.Operations.submit!(
      %{
        "workspaceId" => workspace.id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => "test-device",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
            "operations" => [
              %{
                "command" => "setTableCell",
                "pointer" => %{"table" => "table_row", "id" => human_row_id},
                "path" => [],
                "args" => %{"tableId" => table.id, "rowId" => human_row_id, "fieldId" => status_field.id, "value" => triage_opt.id}
              }
            ]
          }
        ]
      },
      owner
    )

    assert length(Agents.list_sessions(owner, %{"agentId" => agent_id})) == 2

    # Pause & delete triggers via HTTP API.
    owner_conn
    |> patch("/api/agents/#{agent_id}/triggers/#{created_trigger["id"]}", %{"enabled" => false})
    |> json_response(200)

    owner_conn
    |> delete("/api/agents/#{agent_id}/triggers/#{updated_trigger["id"]}")
    |> json_response(200)
  end

  test "writes made during a session record inline change activities with branch and diff metadata", %{
    owner_conn: owner_conn,
    owner: owner,
    workspace: workspace
  } do
    tokens = connect_program(owner_conn, %{"agentName" => "Editor Bot", "accessMode" => "owner_edit"})
    agent_id = agent_id(tokens)
    page = Backend.Blocks.create_root_page!(workspace, owner, "Product Spec")
    block = Backend.Blocks.create_child!(page, owner, %{type: :text, text: "Original draft"})

    {:ok, session} = Agents.start_session(owner, agent_id, %{"prompt" => "Suggest a rewrite"})
    take(tokens, session)

    assert {false, _} =
             mcp(
               tokens,
               "suggest_page_changes",
               %{
                 page_id: page.id,
                 summary: "Tighten draft",
                 changes: [%{op: "update", block_id: block.id, text: "Crisp final draft"}]
               },
               session.id
             )

    assert {false, _} =
             mcp(
               tokens,
               "add_blocks",
               %{page_id: page.id, blocks: [%{type: "text", text: "Added footnote"}]},
               session.id
             )

    change_activities =
      Agents.list_activities(session)
      |> Enum.filter(&(&1.kind == "change"))

    assert [suggestion_change, direct_change] = change_activities
    assert suggestion_change.data["action"] == "suggest_page_changes"
    assert suggestion_change.data["pageTitle"] == "Product Spec"
    assert is_binary(suggestion_change.data["branchId"])
    assert is_binary(suggestion_change.data["branchPageId"])
    assert [
             %{
               "op" => "update",
               "beforeText" => "Original draft",
               "afterText" => "Crisp final draft"
             }
           ] = suggestion_change.data["items"]

    assert direct_change.data["action"] == "add_blocks"
    assert direct_change.data["pageId"] == page.id
    assert [%{"op" => "add", "text" => "Added footnote"}] = direct_change.data["items"]
  end

  test "personal access modes are locked to private space, owner OAuth grants, and disallow triggers", %{
    owner_conn: owner_conn,
    owner: owner,
    workspace: workspace
  } do
    # 1. Personal agent in owner's private space works as expected.
    tokens =
      connect_program(owner_conn, %{"agentName" => "Alice Personal", "accessMode" => "owner_edit"})

    agent_id = agent_id(tokens)
    private_page = Backend.Blocks.create_root_page!(workspace, owner, "Alice Secret")
    assert {false, _} = mcp(tokens, "read_page", %{page_id: private_page.id})

    # 2. Triggers are rejected on personal agents.
    table = Backend.Blocks.create_child!(private_page, owner, %{type: :table, text: "Private Tasks"})

    assert %{"error" => err} =
             owner_conn
             |> post("/api/agents/#{agent_id}/triggers", %{
               "kind" => "table_row_created",
               "tableId" => table.id,
               "promptTemplate" => "Check {{row_title}}"
             })
             |> json_response(422)

    assert err =~ "shared team agents"

    # 3. Even if another user has space_admin on Alice's personal agent page, they cannot connect OAuth to it.
    %{user: other_owner, conn: other_conn} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "owner"})

    share(owner, workspace, other_owner.id, agent(agent_id).block_id, "space_admin")

    redirect = "http://127.0.0.1/callback"

    client =
      build_conn()
      |> post("/api/oauth/register", %{client_name: "Other Runner", redirect_uris: [redirect]})
      |> json_response(201)

    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

    assert other_conn
           |> post("/api/oauth/authorize", %{
             "agentId" => agent_id,
             "client_id" => client["client_id"],
             "redirect_uri" => "http://127.0.0.1:53112/callback",
             "code_challenge" => challenge,
             "code_challenge_method" => "S256",
             "state" => "abc"
           })
           |> response(403)

    # 3b. Switching a shared agent (with a non-owner OAuth grant) to a personal mode revokes non-owner grants.
    shared_tokens = connect_program(owner_conn, %{"agentName" => "Alice Convertible"})
    conv_id = agent_id(shared_tokens)
    share(owner, workspace, other_owner.id, agent(conv_id).block_id, "space_admin")
    other_tokens = connect_program(other_conn, %{"agentId" => conv_id})
    assert other_tokens |> agent_conn() |> get("/api/agent/v1/me") |> Map.get(:status) == 200

    assert owner_conn
           |> patch("/api/agents/#{conv_id}", %{"accessMode" => "owner_read"})
           |> json_response(200)

    assert other_tokens |> agent_conn() |> get("/api/agent/v1/me") |> Map.get(:status) == 401
    assert shared_tokens |> agent_conn() |> get("/api/agent/v1/me") |> Map.get(:status) == 200

    # 4. Moving the agent into a shared space immediately drops active_owner to nil and blocks personal access.
    shared_space =
      Backend.Repo.one!(
        from s in Backend.Permissions.Space,
          where: s.workspace_id == ^workspace.id and s.kind == "shared",
          limit: 1
      )

    agent_row = agent(agent_id)

    agent_row.block
    |> Ecto.Changeset.change(space_id: shared_space.id)
    |> Backend.Repo.update!()

    assert {true, _} = mcp(tokens, "read_page", %{page_id: private_page.id})

    # 5. An agent in a shared space cannot be switched to a personal mode.
    assert %{"error" => space_err} =
             owner_conn
             |> patch("/api/agents/#{agent_id}", %{"accessMode" => "owner_read"})
             |> json_response(422)

    assert space_err =~ "private space"
  end

  test "triggers prevent agent loops via ignoreAgents default, no-op diffing, depth cap, and rate/row dedupe",
       %{owner_conn: owner_conn, owner: owner, workspace: workspace} do
    # Create four shared agents to verify ignoreAgents and chained trigger_depth cap (3).
    tok_a = connect_program(owner_conn, %{"agentName" => "Agent A", "accessMode" => "shared"})
    tok_b = connect_program(owner_conn, %{"agentName" => "Agent B", "accessMode" => "shared"})
    tok_c = connect_program(owner_conn, %{"agentName" => "Agent C", "accessMode" => "shared"})
    tok_d = connect_program(owner_conn, %{"agentName" => "Agent D", "accessMode" => "shared"})

    id_a = agent_id(tok_a)
    id_b = agent_id(tok_b)
    id_c = agent_id(tok_c)
    id_d = agent_id(tok_d)

    root = Backend.Blocks.create_root_page!(workspace, owner, "Pipeline")
    table = Backend.Blocks.create_child!(root, owner, %{type: :table, text: "Issues"})
    Backend.Tables.ensure_required_fields!(workspace.id, owner.id, table.id)

    stage_field =
      Backend.Tables.create_field!(workspace.id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "type" => "select",
        "name" => "Stage",
        "rank" => "b",
        "config" => %{}
      })

    opt = fn name, rank ->
      Backend.Tables.create_field_option!(workspace.id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => stage_field.id,
        "name" => name,
        "rank" => rank
      })
    end

    opt_s1 = opt.("Step 1", "a1")
    _opt_s2 = opt.("Step 2", "a2")
    opt_s3 = opt.("Step 3", "a3")
    opt_s4 = opt.("Step 4", "a4")

    for aid <- [id_a, id_b, id_c, id_d], do: share(owner, workspace, aid, table.id, "editor")

    # Agent A watches Stage = Step 1 (default ignoreAgents: true).
    %{"trigger" => trig_a} =
      owner_conn
      |> post("/api/agents/#{id_a}/triggers", %{
        "kind" => "table_row_updated",
        "tableId" => table.id,
        "fieldId" => stage_field.id,
        "matchValue" => "Step 1",
        "promptTemplate" => "Handle {{row_title}} in {{table}} ({{field}}={{value}})"
      })
      |> json_response(200)

    assert trig_a["ignoreAgents"] == true

    # Agent B watches Stage = Step 2 (default ignoreAgents: true first!).
    %{"trigger" => trig_b} =
      owner_conn
      |> post("/api/agents/#{id_b}/triggers", %{
        "kind" => "table_row_updated",
        "tableId" => table.id,
        "fieldId" => stage_field.id,
        "matchValue" => "Step 2",
        "promptTemplate" => "Step 2 for {{row_title}}"
      })
      |> json_response(200)

    assert trig_b["ignoreAgents"] == true

    # Agent C watches Stage = Step 3 (opt-in ignoreAgents: false).
    %{"trigger" => trig_c} =
      owner_conn
      |> post("/api/agents/#{id_c}/triggers", %{
        "kind" => "table_row_updated",
        "tableId" => table.id,
        "fieldId" => stage_field.id,
        "matchValue" => "Step 3",
        "promptTemplate" => "Step 3 for {{row_title}}",
        "ignoreAgents" => false
      })
      |> json_response(200)

    assert trig_c["ignoreAgents"] == false

    # Agent D watches Stage = Step 4 (opt-in ignoreAgents: false).
    %{"trigger" => _trig_d} =
      owner_conn
      |> post("/api/agents/#{id_d}/triggers", %{
        "kind" => "table_row_updated",
        "tableId" => table.id,
        "fieldId" => stage_field.id,
        "matchValue" => "Step 4",
        "promptTemplate" => "Step 4 for {{row_title}}",
        "ignoreAgents" => false
      })
      |> json_response(200)

    # Human creates a row.
    row_id = Ecto.UUID.generate()

    {:ok, _} =
      Backend.PageWrites.submit(
        owner,
        workspace.id,
        [
          %{
            "command" => "createTableRow",
            "pointer" => %{"table" => "table_row", "id" => row_id},
            "path" => [],
            "args" => %{"tableId" => table.id}
          }
        ],
        "human-dev"
      )

    # 1. Human sets Stage = Step 1 -> fires Agent A (depth 1) with interpolated variables.
    set_stage = fn val ->
      Backend.PageWrites.submit(
        owner,
        workspace.id,
        [
          %{
            "command" => "setTableCell",
            "pointer" => %{"table" => "table_cell", "id" => "#{row_id}:#{stage_field.id}"},
            "path" => [],
            "args" => %{
              "tableId" => table.id,
              "rowId" => row_id,
              "fieldId" => stage_field.id,
              "value" => val
            }
          }
        ],
        "human-dev"
      )
    end

    {:ok, _} = set_stage.(opt_s1.id)
    assert [sess_a] = Agents.list_sessions(owner, agent_id: id_a)
    assert sess_a.trigger_depth == 1
    assert [msg_a] = Agents.list_activities(sess_a)
    assert msg_a.data["text"] =~ "in Issues (Stage=Step 1)"

    # 2. No-op update (setting Stage = Step 1 again) AND active-run dedupe do NOT spawn another session.
    {:ok, _} = set_stage.(opt_s1.id)
    assert length(Agents.list_sessions(owner, agent_id: id_a)) == 1

    # Even changing away and back while sess_a is still active/within cooldown does NOT duplicate.
    {:ok, _} = set_stage.(opt_s3.id)
    {:ok, _} = set_stage.(opt_s1.id)
    assert length(Agents.list_sessions(owner, agent_id: id_a)) == 1

    # 3. Agent A (in depth-1 session) sets Stage = Step 2 -> Agent B ignores it because ignoreAgents is true!
    take(tok_a, sess_a)

    assert {false, _} =
             mcp(
               tok_a,
               "update_table_row",
               %{table_id: table.id, row_id: row_id, values: %{"Stage" => "Step 2"}},
               sess_a.id
             )

    assert Agents.list_sessions(owner, agent_id: id_b) == []

    # 4. Now opt Agent B into agent changes (ignoreAgents: false), reset Stage, and let Agent A chain -> B -> C -> (D blocked at depth 4).
    assert %{"trigger" => %{"ignoreAgents" => false}} =
             owner_conn
             |> patch("/api/agents/#{id_b}/triggers/#{trig_b["id"]}", %{"ignoreAgents" => false})
             |> json_response(200)

    # First reset Stage to Step 1 (not Step 2) so Agent A's write to Step 2 is a real change.
    {:ok, _} = set_stage.(opt_s1.id)

    # Agent A (depth 1) sets Stage = Step 2 -> fires Agent B (depth 2).
    assert {false, _} =
             mcp(
               tok_a,
               "update_table_row",
               %{table_id: table.id, row_id: row_id, values: %{"Stage" => "Step 2"}},
               sess_a.id
             )

    assert [sess_b] = Agents.list_sessions(owner, agent_id: id_b)
    assert sess_b.trigger_depth == 2

    # Agent B (depth 2) sets Stage = Step 3 -> fires Agent C (depth 3).
    # Clear the earlier human-triggered session on Agent C so we assert cleanly on depth 3.
    prev_c_count = length(Agents.list_sessions(owner, agent_id: id_c))

    # Use a fresh row for C->D so row cooldown on C doesn't interfere with the depth test.
    row2_id = Ecto.UUID.generate()

    {:ok, _} =
      Backend.PageWrites.submit(
        owner,
        workspace.id,
        [
          %{
            "command" => "createTableRow",
            "pointer" => %{"table" => "table_row", "id" => row2_id},
            "path" => [],
            "args" => %{"tableId" => table.id}
          }
        ],
        "human-dev"
      )

    take(tok_b, sess_b)

    assert {false, _} =
             mcp(
               tok_b,
               "update_table_row",
               %{table_id: table.id, row_id: row2_id, values: %{"Stage" => "Step 3"}},
               sess_b.id
             )

    c_sessions = Agents.list_sessions(owner, agent_id: id_c)
    assert length(c_sessions) == prev_c_count + 1
    sess_c = Enum.find(c_sessions, &(&1.trigger_row_id == row2_id))
    assert sess_c.trigger_depth == 3

    # Agent C (depth 3) sets Stage = Step 4 -> depth 4 exceeds cap (3), so Agent D MUST NOT fire!
    take(tok_c, sess_c)

    assert {false, _} =
             mcp(
               tok_c,
               "update_table_row",
               %{table_id: table.id, row_id: row2_id, values: %{"Stage" => "Step 4"}},
               sess_c.id
             )

    assert Agents.list_sessions(owner, agent_id: id_d) == []

    # 4b. Prove no-op suppression independently: row2_id is already at Stage = Step 4 and Agent D has 0 sessions.
    # A human re-writing Stage = Step 4 must NOT fire Agent D, whereas changing to Step 1 -> Step 4 DOES fire it.
    set_row2_stage = fn val ->
      Backend.PageWrites.submit(
        owner,
        workspace.id,
        [
          %{
            "command" => "setTableCell",
            "pointer" => %{"table" => "table_cell", "id" => "#{row2_id}:#{stage_field.id}"},
            "path" => [],
            "args" => %{
              "tableId" => table.id,
              "rowId" => row2_id,
              "fieldId" => stage_field.id,
              "value" => val
            }
          }
        ],
        "human-dev"
      )
    end

    {:ok, _} = set_row2_stage.(opt_s4.id)
    assert Agents.list_sessions(owner, agent_id: id_d) == []

    {:ok, _} = set_row2_stage.(opt_s1.id)
    {:ok, _} = set_row2_stage.(opt_s4.id)
    assert length(Agents.list_sessions(owner, agent_id: id_d)) == 1

    # 5. Per-trigger rate limit caps fires at 20 per minute (Agent D has 1 session from the other trigger).
    %{"trigger" => _burst_trig} =
      owner_conn
      |> post("/api/agents/#{id_d}/triggers", %{
        "kind" => "table_row_created",
        "tableId" => table.id,
        "promptTemplate" => "Burst {{row_id}}"
      })
      |> json_response(200)

    burst_ops =
      for _ <- 1..25 do
        %{
          "command" => "createTableRow",
          "pointer" => %{"table" => "table_row", "id" => Ecto.UUID.generate()},
          "path" => [],
          "args" => %{"tableId" => table.id}
        }
      end

    {:ok, _} = Backend.PageWrites.submit(owner, workspace.id, burst_ops, "human-dev")
    assert length(Agents.list_sessions(owner, agent_id: id_d)) == 21
  end

  test "MCP discovery, table/view creation, and rich UI blocks (html, app_embed, database_view)", %{
    owner_conn: owner_conn,
    owner: owner,
    workspace: workspace
  } do
    tokens = connect_program(owner_conn, %{"agentName" => "Builder Bot", "accessMode" => "owner_edit"})

    root = Backend.Blocks.create_root_page!(workspace, owner, "Product Hub")
    app = Backend.Blocks.create_child!(root, owner, %{type: :app, text: "Metrics App"})

    # 1. list_workspace discovers pages and apps without guessing keywords.
    assert {false, list_json} = mcp(tokens, "list_workspace", %{type: "app"})
    list_res = Jason.decode!(list_json)
    assert Enum.any?(list_res["items"], &(&1["id"] == app.id and &1["type"] == "app"))

    # 2. create_table creates a table with typed columns and select/status options.
    assert {false, tbl_json} =
             mcp(tokens, "create_table", %{
               title: "Roadmap",
               parent_page_id: root.id,
               pages_enabled: false,
               fields: [
                 %{name: "Stage", type: "select", options: ["Planned", "Active", "Shipped"]},
                 %{name: "Points", type: "number"},
                 %{name: "Status", type: "status", options: ["Not started", "Blocked"]}
               ]
             })

    tbl = Jason.decode!(tbl_json)
    table_id = tbl["tableId"]
    assert tbl["pagesEnabled"] == false
    stage = Enum.find(tbl["fields"], &(&1["name"] == "Stage"))
    assert stage["type"] == "select"
    assert stage["options"] == ["Planned", "Active", "Shipped"]
    status = Enum.find(tbl["fields"], &(&1["name"] == "Status"))
    assert "Blocked" in status["options"]

    # 3. create_table_view & update_table_view add a custom HTML view and a board view.
    assert {false, html_view_json} =
             mcp(tokens, "create_table_view", %{
               table_id: table_id,
               name: "Dashboard",
               view_type: "html",
               html: "<div data-card>Roadmap v1</div>"
             })

    html_view = Jason.decode!(html_view_json)
    assert html_view["viewType"] == "html"

    assert {false, updated_view_json} =
             mcp(tokens, "update_table_view", %{
               table_id: table_id,
               view_id: html_view["viewId"],
               name: "Live Dashboard",
               html: "<div data-card>Roadmap v2</div>"
             })

    assert Jason.decode!(updated_view_json)["name"] == "Live Dashboard"

    # get_table includes the created view.
    assert {false, schema_json} = mcp(tokens, "get_table", %{table_id: table_id})
    schema = Jason.decode!(schema_json)
    assert Enum.any?(schema["views"], &(&1["id"] == html_view["viewId"] and &1["hasHtml"] == true))

    # 4. add_blocks places html, app_embed, and database_view blocks, and update_block updates html.
    assert {false, add_msg} =
             mcp(tokens, "add_blocks", %{
               page_id: root.id,
               blocks: [
                 %{type: "html", html: "<div data-card>KPI</div>"},
                 %{type: "app_embed", app_id: app.id, entry: "main", props: %{compact: true}},
                 %{type: "database_view", view_id: html_view["viewId"]}
               ]
             })

    assert add_msg =~ "Added 3 block(s):"
    [html_block_id, embed_block_id, db_view_block_id] =
      add_msg |> String.replace_prefix("Added 3 block(s): ", "") |> String.split(", ")

    assert Backend.Repo.get!(Backend.Blocks.Block, html_block_id).properties["html"] == "<div data-card>KPI</div>"
    assert Backend.Repo.get!(Backend.Blocks.Block, embed_block_id).properties["appId"] == app.id
    assert Backend.Repo.get!(Backend.Blocks.Block, db_view_block_id).properties["viewId"] == html_view["viewId"]

    assert {false, _} =
             mcp(tokens, "update_block", %{
               block_id: html_block_id,
               html: "<div data-card>KPI v2</div>"
             })

    assert Backend.Repo.get!(Backend.Blocks.Block, html_block_id).properties["html"] == "<div data-card>KPI v2</div>"
  end

  defp agent_id(tokens) do
    %{"agent" => %{"id" => id}} =
      tokens |> agent_conn() |> get("/api/agent/v1/me") |> json_response(200)

    id
  end

  # Gives `principal_id` a seeded role (`viewer`, `editor`) on a page.
  defp share(actor, workspace, principal_id, block_id, role_key) do
    role =
      Backend.Repo.get_by!(Backend.Permissions.Role,
        workspace_id: workspace.id,
        seed_key: role_key
      )

    {:ok, _} =
      Backend.Permissions.create_binding(actor, workspace, %{
        principal_type: "user",
        principal_id: principal_id,
        role_id: role.id,
        scope_type: "resource",
        scope_id: block_id,
        applies_to_children: true
      })
  end

  # A tool's answer: `{error?, text}`.
  defp mcp(tokens, tool, args, session_id \\ nil) do
    conn = agent_conn(tokens)
    conn = if session_id, do: put_req_header(conn, "draftet-session-id", session_id), else: conn

    %{"result" => %{"isError" => error?, "content" => [%{"text" => text}]}} =
      conn
      |> post("/api/agent/v1/mcp", %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: tool, arguments: args}
      })
      |> json_response(200)

    {error?, text}
  end

  # The agent takes the session's waiting message: its turn starts.
  defp take(tokens, session) do
    message =
      Agents.list_activities(session)
      |> Enum.find(&(&1.kind == "user_message" and &1.status == "pending"))

    tokens
    |> agent_conn()
    |> put("/api/agent/v1/sessions/#{session.id}/activities/#{message.id}", %{status: "completed"})
    |> json_response(200)
  end

  defp no_results({false, "No pages found."}), do: {true, "No pages found."}
  defp no_results(other), do: other

  defp agent(id) do
    {:ok, agent} = Agents.get_agent(Backend.Repo.get!(Backend.Agents.Agent, id).workspace_id, id)
    agent
  end
end
