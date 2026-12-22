defmodule BackendWeb.SsoSecurityHardeningTest do
  use BackendWeb.ConnCase

  alias Backend.Accounts
  alias Backend.Accounts.{AuthIdentity, OIDC, OidcConnection, OidcHttp}
  alias Backend.{CliAuth, Permissions, Repo}
  alias BackendWeb.SessionSocket

  defp create_active_connection(workspace, attrs) do
    base = %{
      name: "Hardened IdP #{System.unique_integer([:positive])}",
      issuer: "https://identity.example.test",
      client_id: "client-#{System.unique_integer([:positive])}",
      client_secret: "super-secret-client-key-1234567890",
      jit_provisioning: true,
      scopes: ["openid", "email", "profile"]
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

  defp sign_hs256_jwt(header, claims, secret) do
    h = header |> Jason.encode!() |> Base.url_encode64(padding: false)
    p = claims |> Jason.encode!() |> Base.url_encode64(padding: false)
    signing_input = "#{h}.#{p}"
    sig = :crypto.mac(:hmac, :sha256, secret, signing_input) |> Base.url_encode64(padding: false)
    "#{signing_input}.#{sig}"
  end

  defp unsigned_jwt(header, claims) do
    h = header |> Jason.encode!() |> Base.url_encode64(padding: false)
    p = claims |> Jason.encode!() |> Base.url_encode64(padding: false)
    "#{h}.#{p}."
  end

  test "Phoenix filter_parameters scrubs OAuth/OIDC/SCIM secrets and auth codes" do
    keys =
      ~w(password clientSecret client_secret token code sso_code state nonce id_token id_token_hint logout_token secret)

    params = Map.new(keys, &{&1, "sensitive-value"})
    filtered = Phoenix.Logger.filter_values(params)

    for key <- keys do
      assert filtered[key] == "[FILTERED]", "Expected #{key} to be filtered from Phoenix logs"
    end
  end

  test "OidcHttp blocks localhost HTTP and private/metadata IPs when strict mode is enabled" do
    prev_localhost = Application.get_env(:backend, :oidc_allow_localhost_http)
    prev_private = Application.get_env(:backend, :oidc_allow_private_ips)

    on_exit(fn ->
      Application.put_env(:backend, :oidc_allow_localhost_http, prev_localhost)
      Application.put_env(:backend, :oidc_allow_private_ips, prev_private)
    end)

    Application.put_env(:backend, :oidc_allow_localhost_http, false)
    Application.put_env(:backend, :oidc_allow_private_ips, false)

    assert {:error, :insecure_scheme} = OidcHttp.validate_url("http://localhost:8080")
    assert {:error, :insecure_scheme} = OidcHttp.validate_url("http://127.0.0.1:4000")
    assert {:error, :private_host_blocked} = OidcHttp.validate_url("https://localhost")
    assert {:error, :private_host_blocked} = OidcHttp.validate_url("https://127.0.0.1")
    assert {:error, :private_host_blocked} = OidcHttp.validate_url("https://169.254.169.254")
    assert {:error, :private_host_blocked} = OidcHttp.validate_url("https://10.0.0.1")
    assert {:error, :private_host_blocked} = OidcHttp.validate_url("https://172.16.0.5")
    assert {:error, :private_host_blocked} = OidcHttp.validate_url("https://192.168.1.10")
    assert {:error, :private_host_blocked} = OidcHttp.validate_url("https://[::1]")
    assert {:error, :private_host_blocked} = OidcHttp.validate_url("https://[fc00::1]")
    assert {:error, :private_host_blocked} = OidcHttp.validate_url("https://[fe80::1]")
    assert {:error, :invalid_url} = OidcHttp.validate_url("https://user:pass@id.example.com")
    assert {:error, :invalid_url} = OidcHttp.validate_url("https://id.example.com#frag")

    assert OidcHttp.private_ip?({0, 0, 0, 0, 0, 0xFFFF, 0xA9FE, 0xA9FE}) == true
    assert OidcHttp.private_ip?({93, 184, 216, 34}) == false
    assert :ok = OidcHttp.validate_url("https://93.184.216.34")
    assert :ok = OidcHttp.validate_url("https://id.example.com")

    # Self-hoster opt-in allows private LAN HTTPS endpoints
    Application.put_env(:backend, :oidc_allow_private_ips, true)
    assert :ok = OidcHttp.validate_url("https://192.168.1.10")
  end

  test "OIDC callback enforces max_age locally against ID token auth_time" do
    defmodule MaxAgeTestStrategy do
      def authorize_url(_config), do: {:ok, %{url: "https://id.test", session_params: %{}}}

      def callback(_config, params) do
        id_token = params["mock_id_token"]

        {:ok,
         %{
           user: %{
             "sub" => "sub-max-age",
             "email" => "maxage@example.test",
             "email_verified" => true
           },
           token: %{"id_token" => id_token}
         }}
      end
    end

    prev_strategy = Application.get_env(:backend, :oidc_strategy)
    Application.put_env(:backend, :oidc_strategy, MaxAgeTestStrategy)

    on_exit(fn ->
      if prev_strategy,
        do: Application.put_env(:backend, :oidc_strategy, prev_strategy),
        else: Application.delete_env(:backend, :oidc_strategy)
    end)

    %{workspace: workspace} = register_and_log_in_user(build_conn())

    connection =
      create_active_connection(workspace, %{auth_params: %{"max_age" => "300"}})

    now = System.os_time(:second)
    fresh_token = unsigned_jwt(%{"alg" => "RS256"}, %{"sub" => "s", "auth_time" => now - 10})
    stale_token = unsigned_jwt(%{"alg" => "RS256"}, %{"sub" => "s", "auth_time" => now - 1000})
    missing_token = unsigned_jwt(%{"alg" => "RS256"}, %{"sub" => "s"})

    assert {:ok, _} =
             OIDC.callback(
               connection,
               "https://app.test/cb",
               %{"mock_id_token" => fresh_token},
               %{}
             )

    assert {:error, :auth_time_expired} =
             OIDC.callback(
               connection,
               "https://app.test/cb",
               %{"mock_id_token" => stale_token},
               %{}
             )

    assert {:error, :auth_time_expired} =
             OIDC.callback(
               connection,
               "https://app.test/cb",
               %{"mock_id_token" => missing_token},
               %{}
             )
  end

  test "DynamicSession sets Secure cookie flag on HTTPS requests or HTTPS public_url" do
    opts =
      BackendWeb.Plugs.DynamicSession.init(
        store: :cookie,
        key: "_test_key",
        signing_salt: "signing_salt",
        same_site: "Lax"
      )

    prev_public = Application.get_env(:backend, :public_url)

    on_exit(fn ->
      Application.put_env(:backend, :public_url, prev_public)
    end)

    # Plain HTTP with HTTP public_url -> secure: false
    Application.put_env(:backend, :public_url, "http://localhost:4000")

    http_conn =
      build_conn(:get, "/")
      |> Map.put(:secret_key_base, String.duplicate("a", 64))
      |> BackendWeb.Plugs.DynamicSession.call(opts)
      |> Plug.Conn.fetch_session()
      |> Plug.Conn.put_session(:k, "v")
      |> Plug.Conn.send_resp(200, "ok")

    refute http_conn.resp_cookies["_test_key"][:secure] == true

    # Proxy TLS (HTTPS public_url) -> secure: true
    Application.put_env(:backend, :public_url, "https://app.example.com")

    https_conn =
      build_conn(:get, "/")
      |> Map.put(:secret_key_base, String.duplicate("a", 64))
      |> BackendWeb.Plugs.DynamicSession.call(opts)
      |> Plug.Conn.fetch_session()
      |> Plug.Conn.put_session(:k, "v")
      |> Plug.Conn.send_resp(200, "ok")

    assert https_conn.resp_cookies["_test_key"][:secure] == true
  end

  test "CLI tokens are permanently revoked when a user is deactivated via SCIM or suspended by admin",
       %{conn: conn} do
    %{conn: owner_conn, workspace: workspace, user: owner} = register_and_log_in_user(conn)

    %{user: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    # Issue a CLI token via Device Authorization flow
    {:ok, code} = CliAuth.create_device_code("Laptop CLI")
    assert {:ok, _} = CliAuth.approve_device_code(member, code.userCode)
    {:ok, %{token: cli_token}} = CliAuth.poll_device_code(code.deviceCode)

    assert {:ok, %{user: _, workspace: _, token: _}} = CliAuth.authenticate_token(cli_token)

    # Create SCIM token and deactivate member
    scim_secret =
      owner_conn
      |> post(~p"/api/workspaces/#{workspace.id}/scim-tokens", %{name: "SCIM Revoke Test"})
      |> json_response(201)
      |> Map.fetch!("secret")

    scim_deactivate =
      build_conn()
      |> put_req_header("authorization", "Bearer #{scim_secret}")
      |> put_req_header("content-type", "application/scim+json")
      |> patch("/scim/v2/Users/#{member.id}", %{
        "Operations" => [%{"op" => "replace", "path" => "active", "value" => false}]
      })

    assert scim_deactivate.status == 200
    assert :error = CliAuth.authenticate_token(cli_token)

    # Reactivating member does NOT resurrect the revoked CLI token
    scim_reactivate =
      build_conn()
      |> put_req_header("authorization", "Bearer #{scim_secret}")
      |> put_req_header("content-type", "application/scim+json")
      |> patch("/scim/v2/Users/#{member.id}", %{
        "Operations" => [%{"op" => "replace", "path" => "active", "value" => true}]
      })

    assert scim_reactivate.status == 200
    assert :error = CliAuth.authenticate_token(cli_token)

    # Also verify admin suspension revokes a newly issued CLI token
    {:ok, code2} = CliAuth.create_device_code("Desktop CLI")
    assert {:ok, _} = CliAuth.approve_device_code(member, code2.userCode)
    {:ok, %{token: cli_token2}} = CliAuth.poll_device_code(code2.deviceCode)
    assert {:ok, %{user: _}} = CliAuth.authenticate_token(cli_token2)

    {:ok, _} = Permissions.update_workspace_member(owner, member, %{"status" => "suspended"})
    {:ok, _} = Permissions.update_workspace_member(owner, Repo.get!(Accounts.WorkspaceUser, member.id), %{"status" => "active"})
    assert :error = CliAuth.authenticate_token(cli_token2)
  end

  test "SCIM endpoints rate-limit repeated invalid bearer attempts with 429 application/scim+json" do
    # Use a distinct remote_ip so we don't collide with other tests
    conn_for_ip = fn ->
      build_conn()
      |> Map.put(:remote_ip, {198, 51, 100, 42})
      |> put_req_header("authorization", "Bearer invalid-scim-token")
    end

    for _ <- 1..30 do
      resp = conn_for_ip.() |> get("/scim/v2/Users")
      assert resp.status == 401
    end

    limited = conn_for_ip.() |> get("/scim/v2/Users")
    assert limited.status == 429
    assert get_resp_header(limited, "content-type") |> hd() =~ "application/scim+json"
    assert get_resp_header(limited, "retry-after") != []
  end

  test "OIDC Back-Channel Logout validates logout_token strictly and revokes matching sessions",
       %{conn: conn} do
    %{workspace: workspace} = register_and_log_in_user(conn)
    secret = "super-secret-client-key-1234567890"
    connection = create_active_connection(workspace, %{client_secret: secret})

    %{user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "member",
        email: "bcl@example.com"
      })

    pw_identity = Repo.get_by!(AuthIdentity, workspace_user_id: member.id, type: "password")

    oidc_identity =
      %AuthIdentity{workspace_id: workspace.id, workspace_user_id: member.id}
      |> AuthIdentity.changeset(%{
        type: "oidc",
        connection_id: connection.id,
        external_subject: "bcl-sub-1"
      })
      |> Repo.insert!()

    pw_token = Accounts.generate_workspace_session(member, pw_identity.id)
    sid1_token = Accounts.generate_workspace_session(member, oidc_identity.id, oidc_sid: "sid-1")
    sid2_token = Accounts.generate_workspace_session(member, oidc_identity.id, oidc_sid: "sid-2")

    topic1 = SessionSocket.id_from_encoded_token(sid1_token)
    topic2 = SessionSocket.id_from_encoded_token(sid2_token)
    :ok = BackendWeb.Endpoint.subscribe(topic1)
    :ok = BackendWeb.Endpoint.subscribe(topic2)

    now = System.os_time(:second)
    openid_config = %{"issuer" => connection.issuer}

    base_claims = %{
      "iss" => connection.issuer,
      "aud" => connection.client_id,
      "iat" => now,
      "jti" => "jti-1",
      "sub" => "bcl-sub-1",
      "events" => %{"http://schemas.openid.net/event/backchannel-logout" => %{}}
    }

    # Reject alg: none
    none_tok = unsigned_jwt(%{"alg" => "none"}, base_claims)

    assert {:error, :invalid_alg} =
             OIDC.backchannel_logout(connection, none_tok, openid_config: openid_config)

    # Reject token containing nonce (ID token replay protection)
    nonce_tok = sign_hs256_jwt(%{"alg" => "HS256"}, Map.put(base_claims, "nonce", "abc"), secret)

    assert {:error, :nonce_forbidden} =
             OIDC.backchannel_logout(connection, nonce_tok, openid_config: openid_config)

    # Reject wrong signature
    bad_sig_tok = sign_hs256_jwt(%{"alg" => "HS256"}, base_claims, "wrong-secret")

    assert {:error, :invalid_signature} =
             OIDC.backchannel_logout(connection, bad_sig_tok, openid_config: openid_config)

    # Reject missing backchannel-logout event
    no_event_tok = sign_hs256_jwt(%{"alg" => "HS256"}, Map.put(base_claims, "events", %{}), secret)

    assert {:error, :missing_logout_event} =
             OIDC.backchannel_logout(connection, no_event_tok, openid_config: openid_config)

    # Valid sid-scoped logout revokes ONLY sid-1 and keeps sid-2 + password session alive
    sid1_tok =
      sign_hs256_jwt(%{"alg" => "HS256"}, Map.put(base_claims, "sid", "sid-1"), secret)

    assert {:ok, 1} = OIDC.backchannel_logout(connection, sid1_tok, openid_config: openid_config)
    assert_receive %Phoenix.Socket.Broadcast{topic: ^topic1, event: "disconnect"}
    assert Accounts.get_workspace_user_by_session_token(sid1_token) == nil
    assert Accounts.get_workspace_user_by_session_token(sid2_token) != nil
    assert Accounts.get_workspace_user_by_session_token(pw_token) != nil

    # Valid sub-only logout via HTTP POST endpoint revokes remaining OIDC session sid-2
    prev_verifier = Application.get_env(:backend, :oidc_logout_token_verifier)

    Application.put_env(:backend, :oidc_logout_token_verifier, fn _conn, tok ->
      case String.split(tok, ".") do
        [_, payload, _] -> {:ok, payload |> Base.url_decode64!(padding: false) |> Jason.decode!()}
        _ -> {:error, :invalid}
      end
    end)

    on_exit(fn ->
      if prev_verifier,
        do: Application.put_env(:backend, :oidc_logout_token_verifier, prev_verifier),
        else: Application.delete_env(:backend, :oidc_logout_token_verifier)
    end)

    sub_only_tok = sign_hs256_jwt(%{"alg" => "HS256"}, Map.put(base_claims, "jti", "jti-2"), secret)

    resp =
      build_conn()
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> post(~p"/auth/oidc/backchannel-logout/#{connection.id}", %{
        "logout_token" => sub_only_tok
      })

    assert resp.status == 200
    assert get_resp_header(resp, "cache-control") == ["no-store"]
    assert_receive %Phoenix.Socket.Broadcast{topic: ^topic2, event: "disconnect"}
    assert Accounts.get_workspace_user_by_session_token(sid2_token) == nil
    assert Accounts.get_workspace_user_by_session_token(pw_token) != nil

    # Invalid request returns 400 with cache-control: no-store
    bad_resp =
      build_conn()
      |> post(~p"/auth/oidc/backchannel-logout/#{connection.id}", %{
        "logout_token" => nonce_tok
      })

    assert bad_resp.status == 400
    assert get_resp_header(bad_resp, "cache-control") == ["no-store"]
  end
end
