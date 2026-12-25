defmodule BackendWeb.MonitoringTest do
  use BackendWeb.ConnCase

  import ExUnit.CaptureLog

  alias BackendWeb.SocketRequest

  describe "GET /internal/metrics" do
    setup do
      on_exit(fn -> Application.delete_env(:backend, :metrics_token) end)
    end

    test "doesn't exist without a token configured", %{conn: conn} do
      assert conn |> get("/internal/metrics") |> response(404)
    end

    test "needs the token, and answers Prometheus", %{conn: conn} do
      Application.put_env(:backend, :metrics_token, "the-token")
      start_supervised!(Backend.Monitoring.Metrics)

      assert conn |> get("/internal/metrics") |> response(401)
      assert build_conn() |> get("/api/health") |> response(200)

      body =
        build_conn()
        |> put_req_header("authorization", "Bearer the-token")
        |> get("/internal/metrics")
        |> response(200)

      assert body =~
               ~s(draftet_http_request_duration_seconds_count{method="GET",route="/api/health",status="200"} 1)
    end
  end

  describe "requests over the socket" do
    @user %{id: "the-user", workspace_id: "the-workspace"}

    test "an unexpected error is logged under the id its answer gives" do
      log =
        capture_log([metadata: [:request_id, :user_id]], fn ->
          assert {:error, %{httpStatus: 500, requestId: id}} =
                   SocketRequest.run("page:load", @user, fn -> raise "broken" end)

          send(self(), {:id, id})
        end)

      assert_received {:id, id}
      assert log =~ "request_id=#{id}"
      assert log =~ "user_id=the-user"
      assert log =~ "page:load failed: ** (RuntimeError) broken"
    end

    test "a refused edit is logged, a page that isn't there isn't" do
      refused = fn -> {:error, %{httpStatus: 403, code: "forbidden", error: "my secret"}} end

      log = capture_log(fn -> SocketRequest.run("transactions:submit", @user, refused) end)
      assert log =~ "transactions:submit refused: 403 forbidden"
      refute log =~ "my secret"

      assert capture_log(fn -> SocketRequest.run("page:load", @user, refused) end) == ""
    end

    test "an app's own error isn't logged" do
      failed = fn -> {:error, %{error: "thrown by the app", httpStatus: 422}} end
      assert capture_log(fn -> SocketRequest.run("fn:mutation", @user, failed) end) == ""
    end
  end

  test "an edit refused for an error that may be ours is logged with where, not what", %{
    conn: conn
  } do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn)

    log =
      capture_log(fn ->
        conn
        |> request("transactions:submit", %{
          "workspaceId" => workspace.id,
          "transactions" => [
            %{"operations" => [%{"command" => "set", "args" => %{"text" => "my secret"}}]}
          ]
        })
        |> json_response(400)
      end)

    assert log =~ ~s(edit refused, ["set"]: )
    assert log =~ "lib/backend/operations.ex"
    refute log =~ "my secret"
  end
end
