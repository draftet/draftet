defmodule BackendWeb.PageControllerTest do
  use BackendWeb.ConnCase

  test "GET / serves the SPA entry", %{conn: conn} do
    conn = get(conn, ~p"/")
    assert html_response(conn, 200) =~ "Backend API"
  end

  test "client-side routes fall back to the SPA entry", %{conn: conn} do
    conn = get(conn, "/inbox")
    assert html_response(conn, 200) =~ "Backend API"
  end

  test "unmatched API paths return 404 JSON instead of the SPA", %{conn: conn} do
    conn = get(conn, "/api/does-not-exist")
    assert json_response(conn, 404) == %{"error" => "not_found"}
  end

  test "ForceSSL redirects HTTP when :force_ssl is enabled except on /api/health" do
    prev_force_ssl = Application.get_env(:backend, :force_ssl)
    opts = BackendWeb.Plugs.ForceSSL.init([])

    on_exit(fn ->
      if is_nil(prev_force_ssl) do
        Application.delete_env(:backend, :force_ssl)
      else
        Application.put_env(:backend, :force_ssl, prev_force_ssl)
      end
    end)

    Application.put_env(:backend, :force_ssl, false)

    http_conn =
      build_conn(:get, "/inbox")
      |> Map.put(:host, "192.168.1.50")
      |> BackendWeb.Plugs.ForceSSL.call(opts)

    refute http_conn.halted

    Application.put_env(:backend, :force_ssl, true)

    redirected =
      build_conn(:get, "/inbox")
      |> Map.put(:host, "app.example.com")
      |> BackendWeb.Plugs.ForceSSL.call(opts)

    assert redirected.halted
    assert redirected.status == 301

    health =
      build_conn(:get, "/api/health")
      |> Map.put(:host, "app.example.com")
      |> BackendWeb.Plugs.ForceSSL.call(opts)

    refute health.halted
  end
end
