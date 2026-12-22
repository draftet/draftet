defmodule BackendWeb.SessionAndIdentityManagementTest do
  use BackendWeb.ConnCase

  alias Backend.Accounts
  alias Backend.Accounts.{AuthIdentity, OIDC, OidcConnection, WorkspaceSession}
  alias Backend.{Permissions, Repo}
  alias BackendWeb.SessionSocket

  setup do
    previous = Application.get_env(:backend, :oidc_strategy)
    Application.put_env(:backend, :oidc_strategy, Backend.TestSupport.FakeOidcStrategy)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backend, :oidc_strategy, previous),
        else: Application.delete_env(:backend, :oidc_strategy)
    end)

    :ok
  end

  defp create_active_oidc_connection(workspace, name \\ "Company SSO") do
    {:ok, connection} =
      OIDC.create(workspace, %{
        name: name,
        issuer: "https://identity.example.test",
        client_id: "client-#{System.unique_integer([:positive])}",
        client_secret: "top-secret",
        scopes: ["openid", "email", "profile"]
      })

    connection
    |> OidcConnection.changeset(%{
      status: "active",
      last_tested_at: DateTime.utc_now(),
      last_test_error: nil
    })
    |> Repo.update!()
  end

  defp link_oidc_identity(workspace, user, connection, subject) do
    %AuthIdentity{workspace_id: workspace.id, workspace_user_id: user.id}
    |> AuthIdentity.changeset(%{
      type: "oidc",
      connection_id: connection.id,
      external_subject: subject
    })
    |> Repo.insert!()
  end

  defp conn_with_token(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
  end

  test "users can list active sessions, revoke a single session, and revoke all other sessions", %{
    conn: conn
  } do
    %{conn: conn, user: user} = register_and_log_in_user(conn)
    password_identity = Repo.get_by!(AuthIdentity, workspace_user_id: user.id, type: "password")

    other_token_1 =
      Accounts.generate_workspace_session(user, password_identity.id,
        user_agent: "Mozilla/5.0 (Macintosh; Intel Mac OS X) Chrome/120.0"
      )

    other_token_2 =
      Accounts.generate_workspace_session(user, password_identity.id,
        user_agent: "Mozilla/5.0 (X11; Linux x86_64) Firefox/122.0"
      )

    # Subscribe to the realtime socket topic for other_token_1 so we verify disconnect broadcast
    socket_topic_1 = SessionSocket.id_from_encoded_token(other_token_1)
    socket_topic_2 = SessionSocket.id_from_encoded_token(other_token_2)
    :ok = BackendWeb.Endpoint.subscribe(socket_topic_1)
    :ok = BackendWeb.Endpoint.subscribe(socket_topic_2)

    list_resp = conn |> get(~p"/api/auth/sessions") |> json_response(200)
    sessions = list_resp["sessions"]
    assert length(sessions) == 3
    assert Enum.count(sessions, & &1["current"]) == 1
    assert hd(sessions)["current"] == true

    chrome_session = Enum.find(sessions, &String.contains?(&1["userAgent"] || "", "Chrome"))
    assert chrome_session["authMethod"] == "password"
    refute chrome_session["current"]

    # Revoke single session
    assert %{"status" => "ok"} =
             conn |> delete(~p"/api/auth/sessions/#{chrome_session["id"]}") |> json_response(200)

    assert_receive %Phoenix.Socket.Broadcast{topic: ^socket_topic_1, event: "disconnect"}
    assert Accounts.get_workspace_user_by_session_token(other_token_1) == nil
    assert Accounts.get_workspace_user_by_session_token(other_token_2) != nil

    # Revoking an unknown or invalid UUID returns 404
    assert conn |> delete(~p"/api/auth/sessions/not-a-uuid") |> json_response(404)

    # Revoke all other sessions
    assert %{"status" => "ok", "revokedCount" => 1} =
             conn |> post(~p"/api/auth/sessions/revoke-others") |> json_response(200)

    assert_receive %Phoenix.Socket.Broadcast{topic: ^socket_topic_2, event: "disconnect"}
    assert Accounts.get_workspace_user_by_session_token(other_token_2) == nil

    # Current session remains active
    remaining = conn |> get(~p"/api/auth/sessions") |> json_response(200)
    assert length(remaining["sessions"]) == 1
    assert hd(remaining["sessions"])["current"] == true
  end

  test "users cannot revoke another user's session via self-service endpoint", %{conn: conn} do
    %{conn: owner_conn, workspace: workspace} = register_and_log_in_user(conn)

    %{user: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    [member_session] = Accounts.list_active_sessions(member.id)

    assert owner_conn |> delete(~p"/api/auth/sessions/#{member_session.id}") |> json_response(404)
    assert length(Accounts.list_active_sessions(member.id)) == 1
  end

  test "admins can view and unlink member OIDC identities, revoking linked sessions and allowing re-link",
       %{conn: conn} do
    %{conn: owner_conn, workspace: workspace} = register_and_log_in_user(conn)
    connection = create_active_oidc_connection(workspace, "Okta")

    %{user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "member",
        email: "alice@example.com"
      })

    password_identity =
      Repo.get_by!(AuthIdentity, workspace_user_id: member.id, type: "password")

    oidc_identity = link_oidc_identity(workspace, member, connection, "sub-old")

    password_token = Accounts.generate_workspace_session(member, password_identity.id)
    oidc_token = Accounts.generate_workspace_session(member, oidc_identity.id)
    oidc_socket_topic = SessionSocket.id_from_encoded_token(oidc_token)
    :ok = BackendWeb.Endpoint.subscribe(oidc_socket_topic)

    overview =
      owner_conn
      |> get(~p"/api/workspaces/#{workspace.id}/members/#{member.id}/auth")
      |> json_response(200)

    assert overview["canManage"] == true
    assert length(overview["identities"]) == 2
    oidc_item = Enum.find(overview["identities"], &(&1["type"] == "oidc"))
    pw_item = Enum.find(overview["identities"], &(&1["type"] == "password"))
    assert oidc_item["connectionName"] == "Okta"
    assert oidc_item["externalSubject"] == "sub-old"
    assert oidc_item["canUnlink"] == true
    assert pw_item["canUnlink"] == true

    # Unlink OIDC identity -> revokes OIDC session, leaves password session intact
    unlink_resp =
      owner_conn
      |> delete(
        ~p"/api/workspaces/#{workspace.id}/members/#{member.id}/identities/#{oidc_identity.id}"
      )
      |> json_response(200)

    assert unlink_resp["revokedSessions"] == 1
    assert_receive %Phoenix.Socket.Broadcast{topic: ^oidc_socket_topic, event: "disconnect"}
    assert Accounts.get_workspace_user_by_session_token(oidc_token) == nil
    assert Accounts.get_workspace_user_by_session_token(password_token) != nil

    # Password identity can no longer be removed now that no active OIDC identity remains
    err_resp =
      owner_conn
      |> delete(
        ~p"/api/workspaces/#{workspace.id}/members/#{member.id}/identities/#{password_identity.id}"
      )
      |> json_response(422)

    assert err_resp["error"] == "last_sign_in_method"

    # Member can re-link on next OIDC sign-in with a new subject
    assert {:ok, _code, _slug} =
             OIDC.finish_login(connection, %{
               "sub" => "sub-new",
               "email" => "alice@example.com",
               "email_verified" => true,
               "name" => "Alice"
             })

    relinked = Repo.get_by!(AuthIdentity, workspace_user_id: member.id, type: "oidc")
    assert relinked.external_subject == "sub-new"
  end

  test "owner password cannot be unlinked and non-owner workspace admins cannot manage an owner's auth",
       %{conn: conn} do
    %{conn: owner_conn, workspace: workspace, user: owner} = register_and_log_in_user(conn)
    connection = create_active_oidc_connection(workspace)
    _owner_oidc = link_oidc_identity(workspace, owner, connection, "owner-sub")

    owner_pw = Repo.get_by!(AuthIdentity, workspace_user_id: owner.id, type: "password")

    # Even the owner cannot remove their own password recovery identity
    resp =
      owner_conn
      |> delete(~p"/api/workspaces/#{workspace.id}/members/#{owner.id}/identities/#{owner_pw.id}")
      |> json_response(422)

    assert resp["error"] == "owner_password_required"

    # Create a non-owner admin with manage_workspace capability
    %{conn: admin_conn, user: admin} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "member",
        email: "admin@example.com"
      })

    {:ok, admin_role} =
      Permissions.create_role(owner, workspace, %{
        "name" => "Workspace Admin",
        "capabilities" => ["manage_workspace"]
      })

    {:ok, _binding} =
      Permissions.create_binding(owner, workspace, %{
        "principalType" => "user",
        "principalId" => admin.id,
        "roleId" => admin_role.id,
        "scopeType" => "workspace",
        "scopeId" => workspace.id
      })

    # Non-owner admin sees canManage: false on owner and gets 403 on mutations
    owner_overview =
      admin_conn
      |> get(~p"/api/workspaces/#{workspace.id}/members/#{owner.id}/auth")
      |> json_response(200)

    assert owner_overview["canManage"] == false
    assert Enum.all?(owner_overview["identities"], &(&1["canUnlink"] == false))

    [owner_session | _] = Accounts.list_active_sessions(owner.id)

    assert admin_conn
           |> delete(~p"/api/workspaces/#{workspace.id}/members/#{owner.id}/sessions/#{owner_session.id}")
           |> json_response(403)

    assert admin_conn
           |> post(~p"/api/workspaces/#{workspace.id}/members/#{owner.id}/sessions/revoke-all")
           |> json_response(403)
  end

  test "admins can revoke individual and all sessions for a member", %{conn: conn} do
    %{conn: owner_conn, workspace: workspace} = register_and_log_in_user(conn)

    %{user: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    pw = Repo.get_by!(AuthIdentity, workspace_user_id: member.id, type: "password")
    token_a = Accounts.generate_workspace_session(member, pw.id)
    token_b = Accounts.generate_workspace_session(member, pw.id)

    sessions = Accounts.list_active_sessions(member.id)
    assert length(sessions) == 3

    target = hd(sessions)

    assert %{"status" => "ok"} =
             owner_conn
             |> delete(~p"/api/workspaces/#{workspace.id}/members/#{member.id}/sessions/#{target.id}")
             |> json_response(200)

    assert length(Accounts.list_active_sessions(member.id)) == 2

    assert %{"status" => "ok", "revokedCount" => 2} =
             owner_conn
             |> post(~p"/api/workspaces/#{workspace.id}/members/#{member.id}/sessions/revoke-all")
             |> json_response(200)

    assert Accounts.list_active_sessions(member.id) == []
    assert Accounts.get_workspace_user_by_session_token(token_a) == nil
    assert Accounts.get_workspace_user_by_session_token(token_b) == nil
  end

  test "SSO rollout summary reports linked/unlinked members, active password sessions, and connection counts",
       %{conn: conn} do
    %{conn: owner_conn, workspace: workspace} = register_and_log_in_user(conn)
    connection = create_active_oidc_connection(workspace, "Authentik")

    %{user: linked_member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "member",
        name: "Linked Member",
        email: "linked@example.com"
      })

    %{user: unlinked_member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "member",
        name: "Unlinked Member",
        email: "unlinked@example.com"
      })

    oidc_identity = link_oidc_identity(workspace, linked_member, connection, "linked-sub")
    _oidc_token = Accounts.generate_workspace_session(linked_member, oidc_identity.id)

    # Create an expired password session to confirm expired sessions are not counted
    unlinked_pw =
      Repo.get_by!(AuthIdentity, workspace_user_id: unlinked_member.id, type: "password")

    {_tok, expired_session} = WorkspaceSession.build(unlinked_member, unlinked_pw.id)

    expired_session
    |> Map.put(:expires_at, DateTime.add(DateTime.utc_now(), -60, :second))
    |> Repo.insert!()

    resp =
      owner_conn
      |> get(~p"/api/workspaces/#{workspace.id}/auth-connections")
      |> json_response(200)

    assert [%{"name" => "Authentik", "linkedUserCount" => 1}] = resp["connections"]

    summary = resp["rolloutSummary"]
    assert summary["activeConnectionCount"] == 1
    assert summary["totalActiveMembers"] == 2
    assert summary["linkedSsoMembers"] == 1
    assert summary["unlinkedMemberCount"] == 1
    assert [%{"email" => "unlinked@example.com", "accountType" => "member"}] = summary["unlinkedMembers"]
    # linked_member (1 from register) + unlinked_member (1 from register), excluding owner and expired session
    assert summary["activePasswordSessions"] == 2
    assert summary["ownerCount"] == 1

    # Also verify permission settings includes authMethods for workspace admins
    settings_resp =
      owner_conn
      |> get(~p"/api/permissions/#{workspace.id}/settings")
      |> json_response(200)

    linked_entry = Enum.find(settings_resp["members"], &(&1["userId"] == linked_member.id))
    unlinked_entry = Enum.find(settings_resp["members"], &(&1["userId"] == unlinked_member.id))
    assert linked_entry["authMethods"] == ["oidc", "password"]
    assert unlinked_entry["authMethods"] == ["password"]

    # Non-admin with valid session cannot access member auth endpoints
    member_conn = conn_with_token(Accounts.generate_workspace_session(linked_member, oidc_identity.id))

    assert member_conn
           |> get(~p"/api/workspaces/#{workspace.id}/members/#{unlinked_member.id}/auth")
           |> json_response(403)
  end
end
