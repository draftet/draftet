defmodule BackendWeb.EnterpriseSsoAndScimTest do
  use BackendWeb.ConnCase

  import Ecto.Query

  alias Backend.Accounts
  alias Backend.Accounts.{OIDC, OidcConnection, WorkspaceUser}
  alias Backend.Permissions
  alias Backend.Permissions.{Group, GroupMembership}
  alias Backend.Repo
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

  defp create_active_connection(workspace, attrs \\ %{}) do
    base = %{
      name: "Enterprise IdP",
      issuer: "https://identity.example.test",
      client_id: "client-#{System.unique_integer([:positive])}",
      client_secret: "top-secret",
      jit_provisioning: true,
      scopes: ["openid", "email", "profile", "groups"]
    }

    {:ok, connection} = OIDC.create(workspace, Map.merge(base, attrs))

    connection
    |> OidcConnection.changeset(%{
      status: "active",
      last_tested_at: DateTime.utc_now(),
      last_test_error: nil
    })
    |> Repo.update!()
  end

  defp scim_conn(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/scim+json")
    |> put_req_header("accept", "application/scim+json")
  end

  test "OIDC claim mappings, extra auth params, and validation work end-to-end", %{conn: conn} do
    %{conn: owner_conn, workspace: workspace} = register_and_log_in_user(conn)
    connection = create_active_connection(workspace)

    # Reject invalid prompt / max_age / non-HTTPS end_session_endpoint
    bad_conn =
      patch(owner_conn, ~p"/api/workspaces/#{workspace.id}/auth-connections/#{connection.id}", %{
        authParams: %{prompt: "bogus", max_age: "-10"},
        endSessionEndpoint: "http://evil.example.com/logout"
      })

    assert %{"errors" => errors} = json_response(bad_conn, 422)
    assert errors["auth_params"]
    assert errors["end_session_endpoint"]

    # Configure custom claims, auth params, and RP-initiated logout
    ok_conn =
      patch(owner_conn, ~p"/api/workspaces/#{workspace.id}/auth-connections/#{connection.id}", %{
        claimMappings: %{
          email: "profile.work_email",
          email_verified: "verified",
          name: "display_name",
          groups: "roles"
        },
        authParams: %{
          prompt: "login",
          max_age: "3600",
          acr_values: "urn:mfa:hw"
        },
        rpInitiatedLogout: true,
        endSessionEndpoint: "https://identity.example.test/protocol/openid-connect/logout"
      })

    assert %{
             "connection" => %{
               "claimMappings" => %{
                 "email" => "profile.work_email",
                 "email_verified" => "verified",
                 "name" => "display_name",
                 "groups" => "roles"
               },
               "authParams" => %{
                 "prompt" => "login",
                 "max_age" => "3600",
                 "acr_values" => "urn:mfa:hw"
               },
               "rpInitiatedLogout" => true,
               "endSessionEndpoint" =>
                 "https://identity.example.test/protocol/openid-connect/logout"
             }
           } = json_response(ok_conn, 200)

    updated = OIDC.get!(workspace.id, connection.id)

    # Verify authorize_url forwards extra auth params to strategy
    assert {:ok, _} = OIDC.authorize_url(updated, "https://app.example.test/callback")
    assert_receive {:authorize_config, strategy_config}
    auth_params = strategy_config[:authorization_params]
    assert auth_params[:prompt] == "login"
    assert auth_params[:max_age] == "3600"
    assert auth_params[:acr_values] == "urn:mfa:hw"

    # Verify custom claim mappings extract email/verified/name/id_token and RP logout URL works
    assert {:ok, code, _slug} =
             OIDC.finish_login(
               updated,
               %{
                 "sub" => "custom-sub-1",
                 "profile" => %{"work_email" => "custom@example.com"},
                 "verified" => true,
                 "display_name" => "Custom User"
               },
               id_token: "id-token-abc-123"
             )

    exchange_resp =
      build_conn()
      |> post(~p"/api/auth/sso/exchange", %{code: code})
      |> json_response(200)

    assert exchange_resp["workspaceUser"]["email"] == "custom@example.com"
    assert exchange_resp["workspaceUser"]["name"] == "Custom User"
    session_token = exchange_resp["token"]

    socket_topic = SessionSocket.id_from_encoded_token(session_token)
    :ok = BackendWeb.Endpoint.subscribe(socket_topic)

    logout_resp =
      build_conn()
      |> put_req_header("authorization", "Bearer #{session_token}")
      |> post(~p"/api/auth/logout")
      |> json_response(200)

    assert_receive %Phoenix.Socket.Broadcast{topic: ^socket_topic, event: "disconnect"}
    assert is_binary(logout_resp["logoutUrl"])
    logout_uri = URI.parse(logout_resp["logoutUrl"])
    assert logout_uri.host == "identity.example.test"
    logout_query = URI.decode_query(logout_uri.query)
    assert logout_query["client_id"] == updated.client_id
    assert logout_query["id_token_hint"] == "id-token-abc-123"
    assert Accounts.get_workspace_user_by_session_token(session_token) == nil
  end

  test "OIDC group claim mappings reconcile SSO-managed memberships without touching manual groups",
       %{conn: conn} do
    %{conn: owner_conn, workspace: workspace, user: owner} = register_and_log_in_user(conn)
    connection = create_active_connection(workspace)

    {:ok, eng_group} = Permissions.create_group(owner, workspace, %{"name" => "Engineering"})
    {:ok, design_group} = Permissions.create_group(owner, workspace, %{"name" => "Design"})
    {:ok, manual_group} = Permissions.create_group(owner, workspace, %{"name" => "All Hands"})

    # Create mappings via API
    m1 =
      owner_conn
      |> post(
        ~p"/api/workspaces/#{workspace.id}/auth-connections/#{connection.id}/group-mappings",
        %{externalGroup: "idp-eng", groupId: eng_group.id}
      )
      |> json_response(201)

    m2 =
      owner_conn
      |> post(
        ~p"/api/workspaces/#{workspace.id}/auth-connections/#{connection.id}/group-mappings",
        %{externalGroup: "idp-design", groupId: design_group.id}
      )
      |> json_response(201)

    assert m1["mapping"]["externalGroup"] == "idp-eng"
    assert m2["mapping"]["groupName"] == "Design"

    # Preview endpoint shows matched & unmatched groups
    preview =
      owner_conn
      |> post(
        ~p"/api/workspaces/#{workspace.id}/auth-connections/#{connection.id}/group-mappings/preview",
        %{groups: ["idp-eng", "idp-unknown"]}
      )
      |> json_response(200)

    assert [%{"groupName" => "Engineering", "matchedBy" => ["idp-eng"]}] =
             preview["matchedGroups"]

    assert preview["unmatchedExternalGroups"] == ["idp-unknown"]

    # First login with idp-eng + idp-design -> joins both mapped groups
    assert {:ok, _code, _slug} =
             OIDC.finish_login(connection, %{
               "sub" => "grp-sub-1",
               "email" => "dev@example.com",
               "email_verified" => true,
               "name" => "Dev User",
               "groups" => ["idp-eng", "idp-design"]
             })

    dev = Accounts.get_workspace_user_by_email(workspace.id, "dev@example.com")
    # Also manually add to All Hands
    {:ok, _} = Permissions.add_group_member(owner, manual_group, dev.id)

    member_group_ids = fn user_id ->
      Repo.all(
        from gm in GroupMembership,
          where: gm.user_id == ^user_id,
          select: gm.group_id
      )
      |> MapSet.new()
    end

    assert member_group_ids.(dev.id) ==
             MapSet.new([eng_group.id, design_group.id, manual_group.id])

    # Login where groups claim is completely missing -> does NOT wipe SSO memberships
    assert {:ok, _code, _slug} =
             OIDC.finish_login(connection, %{
               "sub" => "grp-sub-1",
               "email" => "dev@example.com",
               "email_verified" => true
             })

    assert member_group_ids.(dev.id) ==
             MapSet.new([eng_group.id, design_group.id, manual_group.id])

    # Next login with only idp-eng -> removes Design, keeps Engineering and manual All Hands
    assert {:ok, _code, _slug} =
             OIDC.finish_login(connection, %{
               "sub" => "grp-sub-1",
               "groups" => ["idp-eng"]
             })

    assert member_group_ids.(dev.id) == MapSet.new([eng_group.id, manual_group.id])

    # Deleting the idp-eng mapping cleans up its SSO-managed membership
    assert %{"status" => "ok"} =
             owner_conn
             |> delete(
               ~p"/api/workspaces/#{workspace.id}/auth-connections/#{connection.id}/group-mappings/#{m1["mapping"]["id"]}"
             )
             |> json_response(200)

    assert member_group_ids.(dev.id) == MapSet.new([manual_group.id])
  end

  test "SCIM 2.0 token auth, user lifecycle, session revocation, owner protection, and group sync",
       %{conn: conn} do
    %{conn: owner_conn, workspace: workspace, user: owner} = register_and_log_in_user(conn)

    # Create SCIM token via admin endpoint
    created =
      owner_conn
      |> post(~p"/api/workspaces/#{workspace.id}/scim-tokens", %{name: "Okta Prod"})
      |> json_response(201)

    token_id = created["token"]["id"]
    secret = created["secret"]
    assert String.starts_with?(secret, "dk_scim_")

    # Missing or invalid token returns 401 application/scim+json
    unauth = get(build_conn(), "/scim/v2/Users")
    assert unauth.status == 401
    assert get_resp_header(unauth, "content-type") |> hd() =~ "application/scim+json"

    # Discovery endpoints
    spc = scim_conn(secret) |> get("/scim/v2/ServiceProviderConfig")
    assert spc.status == 200
    assert Jason.decode!(spc.resp_body)["patch"]["supported"] == true

    rt = scim_conn(secret) |> get("/scim/v2/ResourceTypes")
    assert rt.status == 200
    assert Jason.decode!(rt.resp_body)["totalResults"] == 2

    # Create SCIM user
    create_user_resp =
      scim_conn(secret)
      |> post("/scim/v2/Users", %{
        "schemas" => ["urn:ietf:params:scim:schemas:core:2.0:User"],
        "externalId" => "ext-alice-1",
        "userName" => "alice@company.test",
        "name" => %{"givenName" => "Alice", "familyName" => "Smith"},
        "emails" => [%{"value" => "alice@company.test", "type" => "work", "primary" => true}],
        "active" => true
      })

    assert create_user_resp.status == 201
    alice_scim = Jason.decode!(create_user_resp.resp_body)
    alice_id = alice_scim["id"]
    assert alice_scim["userName"] == "alice@company.test"
    assert alice_scim["displayName"] == "Alice Smith"
    assert alice_scim["externalId"] == "ext-alice-1"
    assert alice_scim["active"] == true

    # Duplicate POST returns 409 uniqueness
    dup_resp =
      scim_conn(secret)
      |> post("/scim/v2/Users", %{"userName" => "alice@company.test", "active" => true})

    assert dup_resp.status == 409
    assert Jason.decode!(dup_resp.resp_body)["scimType"] == "uniqueness"

    # Filter by userName and externalId
    filter_resp =
      scim_conn(secret)
      |> get("/scim/v2/Users", %{"filter" => ~s(userName eq "alice@company.test")})

    assert filter_resp.status == 200
    filter_body = Jason.decode!(filter_resp.resp_body)
    assert filter_body["totalResults"] == 1
    assert hd(filter_body["Resources"])["id"] == alice_id

    # Give Alice an active session and verify PATCH active: false suspends & revokes sessions
    alice_user = Repo.get!(WorkspaceUser, alice_id)
    alice_token = Accounts.generate_workspace_session(alice_user)
    alice_topic = SessionSocket.id_from_encoded_token(alice_token)
    :ok = BackendWeb.Endpoint.subscribe(alice_topic)

    patch_deactivate =
      scim_conn(secret)
      |> patch("/scim/v2/Users/#{alice_id}", %{
        "schemas" => ["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
        "Operations" => [
          %{"op" => "Replace", "path" => "active", "value" => false},
          %{"op" => "replace", "path" => "displayName", "value" => "Alice S."}
        ]
      })

    assert patch_deactivate.status == 200
    deactivated = Jason.decode!(patch_deactivate.resp_body)
    assert deactivated["active"] == false
    assert deactivated["displayName"] == "Alice S."
    assert_receive %Phoenix.Socket.Broadcast{topic: ^alice_topic, event: "disconnect"}
    assert Accounts.get_workspace_user_by_session_token(alice_token) == nil

    # Reactivate Alice via pathless PATCH
    patch_reactivate =
      scim_conn(secret)
      |> patch("/scim/v2/Users/#{alice_id}", %{
        "Operations" => [%{"op" => "replace", "value" => %{"active" => true}}]
      })

    assert patch_reactivate.status == 200
    assert Jason.decode!(patch_reactivate.resp_body)["active"] == true

    # Owner cannot be deactivated or deleted via SCIM
    owner_deactivate =
      scim_conn(secret)
      |> patch("/scim/v2/Users/#{owner.id}", %{
        "Operations" => [%{"op" => "replace", "path" => "active", "value" => false}]
      })

    assert owner_deactivate.status == 403

    owner_delete = scim_conn(secret) |> delete("/scim/v2/Users/#{owner.id}")
    assert owner_delete.status == 403

    # Create SCIM Group with Alice, add Owner, remove Alice via Entra-style filter path
    create_group_resp =
      scim_conn(secret)
      |> post("/scim/v2/Groups", %{
        "schemas" => ["urn:ietf:params:scim:schemas:core:2.0:Group"],
        "externalId" => "scim-grp-1",
        "displayName" => "Platform",
        "members" => [%{"value" => alice_id}]
      })

    assert create_group_resp.status == 201
    group_body = Jason.decode!(create_group_resp.resp_body)
    group_id = group_body["id"]
    assert Enum.map(group_body["members"], & &1["value"]) == [alice_id]

    patch_group_resp =
      scim_conn(secret)
      |> patch("/scim/v2/Groups/#{group_id}", %{
        "Operations" => [
          %{"op" => "add", "path" => "members", "value" => [%{"value" => owner.id}]},
          %{"op" => "remove", "path" => ~s(members[value eq "#{alice_id}"])},
          %{"op" => "replace", "path" => "displayName", "value" => "Platform Team"}
        ]
      })

    assert patch_group_resp.status == 200
    patched_group = Jason.decode!(patch_group_resp.resp_body)
    assert patched_group["displayName"] == "Platform Team"
    assert Enum.map(patched_group["members"], & &1["value"]) == [owner.id]

    # Workspace isolation: another workspace's user cannot be added to this workspace's group
    %{user: foreign_user} = register_and_log_in_user(build_conn())

    foreign_resp =
      scim_conn(secret)
      |> patch("/scim/v2/Groups/#{group_id}", %{
        "Operations" => [
          %{"op" => "add", "path" => "members", "value" => [%{"value" => foreign_user.id}]}
        ]
      })

    assert foreign_resp.status == 400

    # Delete SCIM group & delete SCIM user
    assert (scim_conn(secret) |> delete("/scim/v2/Groups/#{group_id}")).status == 204
    assert Repo.get(Group, group_id) == nil

    assert (scim_conn(secret) |> delete("/scim/v2/Users/#{alice_id}")).status == 204
    assert Repo.get!(WorkspaceUser, alice_id).status == "removed"

    # Revoking the SCIM token immediately rejects further requests
    assert %{"status" => "ok"} =
             owner_conn
             |> delete(~p"/api/workspaces/#{workspace.id}/scim-tokens/#{token_id}")
             |> json_response(200)

    assert (scim_conn(secret) |> get("/scim/v2/Users")).status == 401
  end

  test "OIDC profile sync updates name, avatar, and verified email safely while keeping password login in sync",
       %{conn: conn} do
    %{conn: owner_conn, workspace: workspace} = register_and_log_in_user(conn)
    connection = create_active_connection(workspace)

    %{user: alice} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "member",
        name: "Alice Old",
        email: "alice.old@example.com",
        password: "initial-password-123"
      })

    %{user: bob} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "member",
        name: "Bob Existing",
        email: "bob@example.com"
      })

    # First OIDC login links Alice's identity
    assert {:ok, _code, _slug} =
             OIDC.finish_login(connection, %{
               "sub" => "alice-sub",
               "email" => "alice.old@example.com",
               "email_verified" => true,
               "name" => "Alice Old"
             })

    # Subsequent login with new name, avatar, and new verified email updates WorkspaceUser + password identity
    assert {:ok, _code, _slug} =
             OIDC.finish_login(connection, %{
               "sub" => "alice-sub",
               "email" => "alice.new@example.com",
               "email_verified" => true,
               "name" => "Alice New",
               "picture" => "https://cdn.example.test/alice.png"
             })

    reloaded_alice = Repo.get!(WorkspaceUser, alice.id)
    assert reloaded_alice.name == "Alice New"
    assert reloaded_alice.avatar == "https://cdn.example.test/alice.png"
    assert reloaded_alice.email == "alice.new@example.com"

    # Password login now works with new email and not old email
    assert Accounts.authenticate(workspace.slug, "alice.old@example.com", "initial-password-123") ==
             nil

    assert {auth_user, _identity} =
             Accounts.authenticate(workspace.slug, "alice.new@example.com", "initial-password-123")

    assert auth_user.id == alice.id

    # Email collision with Bob: login still succeeds, name updates, email stays alice.new, Bob untouched
    assert {:ok, _code, _slug} =
             OIDC.finish_login(connection, %{
               "sub" => "alice-sub",
               "email" => "bob@example.com",
               "email_verified" => true,
               "name" => "Alice After Collision"
             })

    reloaded_alice = Repo.get!(WorkspaceUser, alice.id)
    assert reloaded_alice.name == "Alice After Collision"
    assert reloaded_alice.email == "alice.new@example.com"
    assert Repo.get!(WorkspaceUser, bob.id).email == "bob@example.com"

    # Disabling syncProfileOnLogin leaves profile untouched on subsequent logins
    patch_resp =
      owner_conn
      |> patch(~p"/api/workspaces/#{workspace.id}/auth-connections/#{connection.id}", %{
        syncProfileOnLogin: false
      })
      |> json_response(200)

    assert patch_resp["connection"]["syncProfileOnLogin"] == false
    disabled_sync_conn = OIDC.get!(workspace.id, connection.id)

    assert {:ok, _code, _slug} =
             OIDC.finish_login(disabled_sync_conn, %{
               "sub" => "alice-sub",
               "email" => "alice.ignored@example.com",
               "email_verified" => true,
               "name" => "Should Not Overwrite"
             })

    reloaded_alice = Repo.get!(WorkspaceUser, alice.id)
    assert reloaded_alice.name == "Alice After Collision"
    assert reloaded_alice.email == "alice.new@example.com"
  end

  test "SCIM email update also keeps password login email in sync", %{conn: conn} do
    %{conn: owner_conn, workspace: workspace} = register_and_log_in_user(conn)

    %{user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "member",
        email: "before@example.com",
        password: "scim-password-123"
      })

    created =
      owner_conn
      |> post(~p"/api/workspaces/#{workspace.id}/scim-tokens", %{name: "SCIM Email Sync"})
      |> json_response(201)

    secret = created["secret"]

    patch_resp =
      scim_conn(secret)
      |> patch("/scim/v2/Users/#{member.id}", %{
        "Operations" => [
          %{"op" => "replace", "path" => "userName", "value" => "after@example.com"}
        ]
      })

    assert patch_resp.status == 200
    assert Accounts.authenticate(workspace.slug, "before@example.com", "scim-password-123") == nil
    assert {auth_user, _} = Accounts.authenticate(workspace.slug, "after@example.com", "scim-password-123")
    assert auth_user.id == member.id
  end
end
