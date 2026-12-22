defmodule BackendWeb.HealthControllerTest do
  use BackendWeb.ConnCase, async: true

  test "GET /api/health reports database readiness", %{conn: conn} do
    conn = get(conn, ~p"/api/health")
    assert %{"status" => "ok"} = json_response(conn, 200)
  end
end
