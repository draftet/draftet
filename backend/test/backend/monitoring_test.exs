defmodule Backend.MonitoringTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Backend.Monitoring
  alias Backend.Monitoring.{Handlers, Metrics}

  setup do
    on_exit(fn -> Logger.reset_metadata() end)
  end

  describe "jobs" do
    test "a failed step is logged and still fails" do
      log =
        capture_log([metadata: [:job, :request_id]], fn ->
          assert_raise RuntimeError, "no disk", fn ->
            Monitoring.job("sweep", fn -> raise "no disk" end)
          end
        end)

      assert log =~ "job failed: ** (RuntimeError) no disk"
      assert log =~ "job=sweep"
      assert log =~ "request_id="
      assert log =~ "monitoring_test.exs"
      assert Logger.metadata()[:job] == nil
    end

    test "a job that gives up is logged" do
      log =
        capture_log(fn ->
          :telemetry.execute([:endurant, :execution, :failed], %{count: 1}, %{
            workflow: "dispatch_push",
            error_kind: "exception"
          })
        end)

      assert log =~ "job gave up: dispatch_push (exception)"
    end
  end

  test "a description of an error leaves out its message and arguments" do
    {error, stacktrace} =
      try do
        Map.fetch!(%{"text" => "my secret"}, "missing")
      rescue
        error -> {error, __STACKTRACE__}
      end

    description = Monitoring.describe(error, [{String, :trim, ["my secret"], []} | stacktrace])

    assert description =~ ~s|KeyError ("missing")|
    assert description =~ "String.trim/1"
    refute description =~ "my secret"
  end

  test "another process logs for the same request" do
    Monitoring.begin("the-request")
    Monitoring.identify(%{id: "the-user", workspace_id: "the-workspace"})

    metadata = fn -> Logger.metadata() |> Keyword.take([:request_id, :user_id]) |> Enum.sort() end

    assert [request_id: "the-request", user_id: "the-user"] =
             Task.await(Task.async(Monitoring.carry(metadata)))
  end

  test "a request starts without the user of the last one on its connection" do
    Monitoring.identify(%{id: "the-last-user", workspace_id: "the-last-workspace"})

    Handlers.handle([:phoenix, :endpoint, :start], %{}, %{conn: %Plug.Conn{method: "GET"}}, nil)

    assert Logger.metadata()[:user_id] == nil
    assert Logger.metadata()[:workspace_id] == nil
  end

  test "requests that monitoring makes itself aren't traced or logged" do
    for {path, polled} <- [
          {"/api/health", true},
          {"/internal/metrics", true},
          {"/api/pages", false}
        ] do
      conn = Plug.Test.conn(:get, path)

      assert Handlers.polled?(conn) == polled
      assert BackendWeb.Endpoint.log_level(conn) == if(polled, do: false, else: :info)
    end
  end

  test "a slow query is logged without its values" do
    second = System.convert_time_unit(1, :second, :native)

    log =
      capture_log(fn ->
        for seconds <- [1, 3] do
          Handlers.handle(
            [:backend, :repo, :query],
            %{query_time: seconds * second, total_time: seconds * second},
            %{query: "SELECT $1", params: ["my secret"], result: {:ok, nil}, source: nil},
            nil
          )
        end
      end)

    assert log =~ "slow query, 3000 ms: SELECT $1"
    refute log =~ "1000 ms"
    refute log =~ "my secret"
  end

  test "every metric exports, without labels that grow with use" do
    start_supervised!(Metrics)

    duration = System.convert_time_unit(40, :millisecond, :native)

    :telemetry.execute([:backend, :socket_request, :stop], %{duration: duration}, %{
      event: "transactions:submit",
      result: "refused"
    })

    Monitoring.function_failure(:checkout_timeout, app_id: "the-app")
    Metrics.measure()

    export = IO.iodata_to_binary(Metrics.export())

    assert export =~
             ~r/draftet_socket_request_duration_seconds_count\{event="transactions:submit",result="refused"\} 1/

    # In seconds, the parts of one included.
    assert export =~ ~r/draftet_socket_request_duration_seconds_sum\{[^}]*\} 0\.04\n/
    assert export =~ ~r/draftet_socket_request_duration_seconds_bucket\{[^}]*le="0\.025"\} 0\n/
    assert export =~ ~r/draftet_socket_request_duration_seconds_bucket\{[^}]*le="0\.05"\} 1\n/

    assert export =~ ~r/draftet_function_failures_total\{reason="checkout_timeout"\} 1/
    assert export =~ "draftet_function_runner_capacity"
    refute export =~ "the-app"

    labels = Metrics.metrics() |> Enum.flat_map(& &1.tags) |> Enum.uniq()

    assert labels --
             ~w(method route status event result ok kind reason workflow platform feature period)a ==
             []
  end
end
