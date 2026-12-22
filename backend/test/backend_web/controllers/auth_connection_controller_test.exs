defmodule BackendWeb.AuthConnectionControllerTest do
  use BackendWeb.ConnCase

  setup do
    previous = Application.get_env(:backend, :oidc_strategy)
    Application.put_env(:backend, :oidc_strategy, Backend.TestSupport.FakeOidcStrategy)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backend, :oidc_strategy, previous),
        else: Application.delete_env(:backend, :oidc_strategy)
    end)
  end

  test "owners can manage workspace OIDC connections and public login discovery exposes no secrets",
       %{conn: conn} do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn)

    conn =
      post(conn, ~p"/api/workspaces/#{workspace.id}/auth-connections", %{
        name: "Company SSO",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "top-secret",
        jitProvisioning: false,
        scopes: ["openid", "email", "profile"]
      })

    assert %{
             "connection" => %{
               "id" => connection_id,
               "name" => "Company SSO",
               "status" => "draft",
               "hasClientSecret" => true,
               "redirectUri" => redirect_uri
             }
           } = json_response(conn, 201)

    refute response(conn, 201) =~ "top-secret"
    assert String.ends_with?(redirect_uri, "/auth/oidc/callback/#{connection_id}")

    test_conn =
      post(conn, ~p"/api/workspaces/#{workspace.id}/auth-connections/#{connection_id}/test")

    assert %{"testUrl" => test_url} = json_response(test_conn, 200)
    request_conn = get(build_conn(), URI.parse(test_url).path)

    callback_conn =
      request_conn
      |> recycle()
      |> get(~p"/auth/oidc/callback/#{connection_id}?code=test-code&state=state")

    callback_query = callback_conn |> redirected_to(302) |> URI.parse() |> Map.fetch!(:query)
    assert URI.decode_query(callback_query)["sso_test"] == "success"

    activate_conn =
      post(conn, ~p"/api/workspaces/#{workspace.id}/auth-connections/#{connection_id}/activate")

    assert %{"connection" => %{"status" => "active"}} = json_response(activate_conn, 200)

    public_conn = build_conn() |> get(~p"/api/auth/#{workspace.slug}/methods")

    assert %{"methods" => [%{"id" => ^connection_id, "name" => "Company SSO"}]} =
             json_response(public_conn, 200)

    policy_conn =
      patch(conn, ~p"/api/workspaces/#{workspace.id}/auth-policy", %{
        authenticationPolicy: "sso_required"
      })

    assert %{"authenticationPolicy" => "sso_required"} = json_response(policy_conn, 200)

    public_conn = build_conn() |> get(~p"/api/auth/#{workspace.slug}/methods")
    assert %{"passwordLogin" => "owner_recovery"} = json_response(public_conn, 200)
  end

  test "members without workspace administration cannot manage connections", %{conn: conn} do
    workspace = Backend.Workspaces.create_workspace!(%{name: "Restricted"})
    %{conn: conn} = register_and_log_in_user(conn, %{workspace: workspace, role: "member"})

    conn = get(conn, ~p"/api/workspaces/#{workspace.id}/auth-connections")
    assert %{"error" => "forbidden"} = json_response(conn, 403)
  end

  test "requiring SSO without an active provider is rejected", %{conn: conn} do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn)

    conn =
      patch(conn, ~p"/api/workspaces/#{workspace.id}/auth-policy", %{
        authenticationPolicy: "sso_required"
      })

    assert %{"error" => "active_sso_connection_required"} = json_response(conn, 422)
  end

  test "a connection cannot be activated before a provider round-trip succeeds", %{conn: conn} do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn)

    create_conn =
      post(conn, ~p"/api/workspaces/#{workspace.id}/auth-connections", %{
        name: "Untested",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "top-secret"
      })

    connection_id = json_response(create_conn, 201)["connection"]["id"]

    activate_conn =
      post(conn, ~p"/api/workspaces/#{workspace.id}/auth-connections/#{connection_id}/activate")

    assert %{"error" => "connection_test_required"} = json_response(activate_conn, 422)
  end
end
