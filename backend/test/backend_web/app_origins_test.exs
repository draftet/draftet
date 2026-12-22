defmodule BackendWeb.AppOriginsTest do
  use BackendWeb.ConnCase, async: true

  alias Backend.{Accounts, Blocks}
  alias Backend.Apps.OAuth

  test "the mobile app may call the API", %{conn: conn} do
    preflight =
      conn
      |> put_req_header("origin", "capacitor://localhost")
      |> put_req_header("access-control-request-method", "POST")
      |> put_req_header("access-control-request-headers", "b3, authorization, content-type")
      |> options("/api/auth/login")

    assert preflight.status == 204
    assert get_resp_header(preflight, "access-control-allow-origin") == ["capacitor://localhost"]

    assert get_resp_header(preflight, "access-control-allow-headers") == [
             "b3, authorization, content-type"
           ]

    answer =
      build_conn()
      |> put_req_header("origin", "https://localhost")
      |> get("/api/auth/me")

    assert get_resp_header(answer, "access-control-allow-origin") == ["https://localhost"]
  end

  test "other origins aren't allowed", %{conn: conn} do
    answer =
      conn
      |> put_req_header("origin", "https://elsewhere.example")
      |> get("/api/auth/me")

    assert get_resp_header(answer, "access-control-allow-origin") == []
  end

  test "dynamic CORS allows registered App OAuth redirect origins on app client & token endpoints only" do
    {:ok, {owner, _workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "CORS Owner",
        email: "cors-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "CORS Workspace"
      })

    app_a = Blocks.create_child!(root, owner, %{type: :app, text: "App A", properties: %{}})
    app_b = Blocks.create_child!(root, owner, %{type: :app, text: "App B", properties: %{}})

    client =
      OAuth.create_client!(owner, app_a, %{
        "name" => "Portal Frontend",
        "redirectUris" => [
          "https://portal.example.com/auth/callback",
          "http://localhost:3000/callback",
          "http://[::1]:4000/callback"
        ]
      })

    # Preflight on App A query & mutation succeeds for registered origins (https, localhost, IPv6).
    for origin <- ["https://portal.example.com", "http://localhost:3000", "http://[::1]:4000"],
        action <- ["query", "mutation"] do
      resp =
        build_conn()
        |> put_req_header("origin", origin)
        |> put_req_header("access-control-request-method", "POST")
        |> put_req_header("access-control-request-headers", "authorization, content-type")
        |> options("/api/app/v1/#{app_a.id}/#{action}")

      assert resp.status == 204
      assert get_resp_header(resp, "access-control-allow-origin") == [origin]
      assert get_resp_header(resp, "access-control-allow-methods") == ["POST"]
      assert get_resp_header(resp, "access-control-allow-headers") == ["authorization, content-type"]
      assert get_resp_header(resp, "access-control-allow-credentials") == []
      assert get_resp_header(resp, "vary") == ["origin"]
    end

    # Actual POST response carries CORS headers even when unauthenticated (401).
    post_resp =
      build_conn()
      |> put_req_header("origin", "https://portal.example.com")
      |> post("/api/app/v1/#{app_a.id}/query", %{"name" => "hello"})

    assert post_resp.status == 401
    assert get_resp_header(post_resp, "access-control-allow-origin") == ["https://portal.example.com"]
    assert get_resp_header(post_resp, "access-control-allow-credentials") == []

    # OAuth token & revoke endpoints allow any alive app's registered client origin.
    for path <- ["/api/app/oauth/token", "/api/app/oauth/revoke"] do
      resp =
        build_conn()
        |> put_req_header("origin", "https://portal.example.com")
        |> put_req_header("access-control-request-method", "POST")
        |> options(path)

      assert resp.status == 204
      assert get_resp_header(resp, "access-control-allow-origin") == ["https://portal.example.com"]
    end

    # App A's origin is NOT allowed on App B's client endpoints.
    cross_app =
      build_conn()
      |> put_req_header("origin", "https://portal.example.com")
      |> post("/api/app/v1/#{app_b.id}/query", %{"name" => "hello"})

    assert get_resp_header(cross_app, "access-control-allow-origin") == []

    # Registered origin is NOT allowed on deploy, OAuth authorize, or workspace API routes.
    for {method, path} <- [
          {:post, "/api/app/v1/#{app_a.id}/deploy"},
          {:post, "/api/app/oauth/authorize"},
          {:get, "/api/auth/me"},
          {:get, "/api/apps/#{app_a.id}"}
        ] do
      resp =
        build_conn()
        |> put_req_header("origin", "https://portal.example.com")
        |> dispatch(@endpoint, method, path)

      assert get_resp_header(resp, "access-control-allow-origin") == []
    end

    # Unregistered, prefix-spoofed, null, or malformed origins are rejected.
    for bad_origin <- [
          "https://evil.example",
          "https://portal.example.com.evil.com",
          "http://localhost:3001",
          "https://portal.example.com/auth/callback",
          "null"
        ] do
      resp =
        build_conn()
        |> put_req_header("origin", bad_origin)
        |> post("/api/app/v1/#{app_a.id}/query", %{"name" => "hello"})

      assert get_resp_header(resp, "access-control-allow-origin") == []
    end

    # Deleting the OAuth client immediately revokes CORS for its origins.
    :ok = OAuth.delete_client!(owner, app_a, client.id)

    after_delete =
      build_conn()
      |> put_req_header("origin", "https://portal.example.com")
      |> post("/api/app/v1/#{app_a.id}/query", %{"name" => "hello"})

    assert get_resp_header(after_delete, "access-control-allow-origin") == []

    token_after_delete =
      build_conn()
      |> put_req_header("origin", "https://portal.example.com")
      |> post("/api/app/oauth/token", %{})

    assert get_resp_header(token_after_delete, "access-control-allow-origin") == []
  end
end
