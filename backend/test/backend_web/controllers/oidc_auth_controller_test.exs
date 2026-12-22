defmodule BackendWeb.OidcAuthControllerTest do
  use BackendWeb.ConnCase

  alias Backend.Accounts
  alias Backend.Accounts.OIDC

  setup do
    previous = Application.get_env(:backend, :oidc_strategy)
    Application.put_env(:backend, :oidc_strategy, Backend.TestSupport.FakeOidcStrategy)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backend, :oidc_strategy, previous),
        else: Application.delete_env(:backend, :oidc_strategy)
    end)
  end

  test "a desktop client's sign-in comes back to its port on this machine", %{conn: conn} do
    workspace = Backend.Workspaces.create_workspace!(%{name: "SSO Desktop"})

    {:ok, {_user, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Member",
        email: "member@example.test",
        password: "very-secure-password"
      })

    {:ok, connection} =
      OIDC.create(workspace, %{
        name: "Company SSO",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "top-secret"
      })

    {:ok, connection} = connection |> mark_tested() |> OIDC.activate()

    location =
      conn
      |> get(~p"/auth/oidc/#{workspace.slug}/#{connection.id}?desktop_port=49152")
      |> recycle()
      |> get(~p"/auth/oidc/callback/#{connection.id}?code=authorization-code&state=state")
      |> redirected_to(302)

    uri = URI.parse(location)
    assert {uri.scheme, uri.host, uri.port} == {"http", "127.0.0.1", 49152}
    assert %{"sso_code" => _} = URI.decode_query(uri.query)
  end

  test "the mobile app's sign-in comes back through its URL scheme", %{conn: conn} do
    workspace = Backend.Workspaces.create_workspace!(%{name: "SSO Mobile"})

    {:ok, {_user, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Member",
        email: "member@example.test",
        password: "very-secure-password"
      })

    {:ok, connection} =
      OIDC.create(workspace, %{
        name: "Company SSO",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "top-secret"
      })

    {:ok, connection} = connection |> mark_tested() |> OIDC.activate()

    location =
      conn
      |> get(~p"/auth/oidc/#{workspace.slug}/#{connection.id}?client=mobile")
      |> recycle()
      |> get(~p"/auth/oidc/callback/#{connection.id}?code=authorization-code&state=state")
      |> redirected_to(302)

    uri = URI.parse(location)
    assert {uri.scheme, uri.host} == {"draftet", "sso"}
    assert %{"sso_code" => _, "workspace" => slug} = URI.decode_query(uri.query)
    assert slug == workspace.slug
  end

  test "a port that isn't a desktop client's is ignored", %{conn: conn} do
    workspace = Backend.Workspaces.create_workspace!(%{name: "SSO Web"})

    {:ok, {_user, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Member",
        email: "member@example.test",
        password: "very-secure-password"
      })

    {:ok, connection} =
      OIDC.create(workspace, %{
        name: "Company SSO",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "top-secret"
      })

    {:ok, connection} = connection |> mark_tested() |> OIDC.activate()

    location =
      conn
      |> get(~p"/auth/oidc/#{workspace.slug}/#{connection.id}?desktop_port=80")
      |> recycle()
      |> get(~p"/auth/oidc/callback/#{connection.id}?code=authorization-code&state=state")
      |> redirected_to(302)

    refute String.starts_with?(location, "http://127.0.0.1")
  end

  test "OIDC request, callback, and one-time exchange create a workspace session", %{conn: conn} do
    workspace = Backend.Workspaces.create_workspace!(%{name: "SSO Login"})

    {:ok, {_user, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Member",
        email: "member@example.test",
        password: "very-secure-password"
      })

    {:ok, connection} =
      OIDC.create(workspace, %{
        name: "Company SSO",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "top-secret"
      })

    {:ok, connection} = connection |> mark_tested() |> OIDC.activate()

    request_conn = get(conn, ~p"/auth/oidc/#{workspace.slug}/#{connection.id}")
    assert redirected_to(request_conn, 302) =~ "https://identity.example.test/authorize"
    assert_received {:authorize_config, config}
    assert config[:code_verifier] == true
    assert is_binary(config[:nonce])
    assert byte_size(config[:nonce]) >= 32
    assert config[:authorization_params][:scope] == "email profile"

    callback_conn =
      request_conn
      |> recycle()
      |> get(~p"/auth/oidc/callback/#{connection.id}?code=authorization-code&state=state")

    location = redirected_to(callback_conn, 302)
    assert_received {:callback_config, callback_config, %{"code" => "authorization-code"}}
    assert callback_config[:session_params].code_verifier == "verifier"

    code =
      location
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("sso_code")

    exchange_conn = post(build_conn(), ~p"/api/auth/sso/exchange", %{code: code})

    assert %{"token" => token, "workspace" => %{"id" => workspace_id}} =
             json_response(exchange_conn, 200)

    assert workspace_id == workspace.id
    assert Accounts.get_workspace_user_by_session_token(token).workspace_id == workspace.id

    reused_conn = post(build_conn(), ~p"/api/auth/sso/exchange", %{code: code})
    assert %{"error" => "invalid login code"} = json_response(reused_conn, 401)
  end

  test "the callback exposes a safe error code when the provider does not verify email", %{
    conn: conn
  } do
    workspace = Backend.Workspaces.create_workspace!(%{name: "Unverified SSO"})

    {:ok, connection} =
      OIDC.create(workspace, %{
        name: "Company SSO",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "top-secret",
        jitProvisioning: true
      })

    {:ok, connection} = connection |> mark_tested() |> OIDC.activate()

    request_conn = get(conn, ~p"/auth/oidc/#{workspace.slug}/#{connection.id}")

    callback_conn =
      request_conn
      |> recycle()
      |> get(
        ~p"/auth/oidc/callback/#{connection.id}?code=authorization-code&state=state&test_email_unverified=true"
      )

    query = callback_conn |> redirected_to(302) |> URI.parse() |> Map.fetch!(:query)
    assert %{"oidc_error" => "email_not_verified"} = URI.decode_query(query)
  end

  test "password login is rate limited", %{conn: conn} do
    workspace = Backend.Workspaces.create_workspace!(%{name: "Rate limited"})

    for _ <- 1..10 do
      response =
        post(conn, ~p"/api/auth/login", %{
          workspace: workspace.slug,
          email: "missing@example.test",
          password: "wrong-password"
        })

      assert response.status == 401
    end

    limited =
      post(conn, ~p"/api/auth/login", %{
        workspace: workspace.slug,
        email: "missing@example.test",
        password: "wrong-password"
      })

    assert %{"error" => "rate_limited", "retryAfter" => retry_after} =
             json_response(limited, 429)

    assert retry_after > 0
    assert get_resp_header(limited, "retry-after") != []
  end

  test "OIDC login preserves safe relative return_to and strips external URLs", %{conn: conn} do
    workspace = Backend.Workspaces.create_workspace!(%{name: "SSO ReturnTo"})

    {:ok, {_user, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Member",
        email: "member@example.test",
        password: "very-secure-password"
      })

    {:ok, connection} =
      OIDC.create(workspace, %{
        name: "Company SSO",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "top-secret"
      })

    {:ok, connection} = connection |> mark_tested() |> OIDC.activate()

    return_to = "/oauth/authorize?client_id=abc&state=123"

    location =
      conn
      |> get(
        ~p"/auth/oidc/#{workspace.slug}/#{connection.id}?#{%{return_to: return_to}}"
      )
      |> recycle()
      |> get(~p"/auth/oidc/callback/#{connection.id}?code=authorization-code&state=state")
      |> redirected_to(302)

    query = location |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["return_to"] == return_to
    assert is_binary(query["sso_code"])

    # Protocol-relative or absolute URLs must be ignored.
    unsafe_location =
      build_conn()
      |> get(
        ~p"/auth/oidc/#{workspace.slug}/#{connection.id}?#{%{return_to: "//evil.example/steal"}}"
      )
      |> recycle()
      |> get(~p"/auth/oidc/callback/#{connection.id}?code=authorization-code&state=state")
      |> redirected_to(302)

    unsafe_query = unsafe_location |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    refute Map.has_key?(unsafe_query, "return_to")
  end

  defp mark_tested(connection) do
    connection
    |> Backend.Accounts.OidcConnection.changeset(%{last_tested_at: DateTime.utc_now()})
    |> Backend.Repo.update!()
  end
end
