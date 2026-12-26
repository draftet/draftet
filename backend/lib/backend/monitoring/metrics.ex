defmodule Backend.Monitoring.Metrics do
  @moduledoc """
  The metrics Prometheus reads from `/internal/metrics`. Collected only with `METRICS_TOKEN` set.

  Labels never name a workspace, user, app or function: each would be a series of its own.
  """

  use Supervisor

  import Telemetry.Metrics

  alias Backend.Monitoring.Handlers

  defmodule Buckets do
    @moduledoc false
    # In units of 10 ns (`duration/3`), from 5 ms to a minute.
    use Peep.Buckets.Custom,
      buckets: [
        500_000,
        1_000_000,
        2_500_000,
        5_000_000,
        10_000_000,
        25_000_000,
        50_000_000,
        100_000_000,
        250_000_000,
        500_000_000,
        1_000_000_000,
        3_000_000_000,
        6_000_000_000
      ]
  end

  def enabled?, do: is_binary(Application.get_env(:backend, :metrics_token))

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Peep, name: __MODULE__.Peep, metrics: metrics()},
      {:telemetry_poller, measurements: [{__MODULE__, :measure, []}], period: 10_000},
      # Once the server is up, then hourly.
      Supervisor.child_spec(
        {:telemetry_poller,
         name: __MODULE__.ProductPoller,
         measurements: [{Backend.Monitoring.Product, :measure, []}],
         period: :timer.hours(1),
         init_delay: 15_000},
        id: :product_poller
      )
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc "In Prometheus' text format."
  def export, do: __MODULE__.Peep |> Peep.get_all_metrics() |> Peep.Prometheus.export()

  def metrics do
    [
      # Requests
      duration("draftet.http.request.duration", [:phoenix, :endpoint, :stop],
        tags: [:method, :route, :status],
        tag_values:
          &%{method: &1.conn.method, route: Handlers.route(&1.conn), status: &1.conn.status},
        description: "HTTP requests"
      ),
      duration("draftet.socket.request.duration", [:backend, :socket_request, :stop],
        tags: [:event, :result],
        description: "Requests over the workspace socket, edits among them"
      ),

      # Data transferred, without headers: HTTP bodies as compressed for the client
      bytes("draftet.http.sent", [:bandit, :request, :stop], :resp_body_bytes,
        tags: [:route],
        tag_values: &%{route: transfer_route(&1)},
        description: "Response bodies sent over HTTP"
      ),
      bytes("draftet.http.received", [:bandit, :request, :stop], :req_body_bytes,
        tags: [:route],
        tag_values: &%{route: transfer_route(&1)},
        description: "Request bodies received over HTTP"
      ),
      bytes("draftet.socket.sent", [:backend, :socket, :sent], :bytes,
        tags: [:event],
        description: "Messages sent over the workspace socket, to each client"
      ),
      counter("draftet.socket.sent.messages.total",
        event_name: [:backend, :socket, :sent],
        measurement: :bytes,
        tags: [:event]
      ),
      bytes("draftet.socket.received", [:backend, :socket, :received], :bytes,
        tags: [:event],
        description: "Messages received over the workspace socket"
      ),

      # Realtime
      last_value("draftet.workspace.sessions.count",
        event_name: [:backend, :monitoring, :sessions],
        measurement: :count,
        description: "Clients with a delivery session, those gone for under two minutes included"
      ),
      duration("draftet.workspace.event.delay", [:backend, :workspace_delivery, :event],
        description: "From an event's write to its delivery"
      ),
      counter("draftet.workspace.event.skipped.total",
        event_name: [:backend, :workspace_delivery, :skipped],
        measurement: :count,
        description: "Events that couldn't be prepared and reached nobody"
      ),
      counter("draftet.workspace.resyncs.total",
        event_name: [:backend, :workspace_delivery, :resync],
        measurement: :count,
        description: "Clients that had to load everything again"
      ),
      duration("draftet.live.query.run.duration", [:backend, :live_queries, :run],
        tags: [:ok],
        tag_values: &%{ok: &1.ok?},
        description: "Runs of live queries"
      ),

      # App functions
      duration("draftet.function.run.duration", [:backend, :functions, :run],
        tags: [:kind, :result],
        description: "Runs of app functions, each attempt of a mutation"
      ),
      counter("draftet.function.failures.total",
        event_name: [:backend, :functions, :failure],
        measurement: :count,
        tags: [:reason],
        description: "App functions that failed because of the server"
      ),
      counter("draftet.function.retries.total",
        event_name: [:backend, :functions, :retry],
        measurement: :attempt,
        description: "Mutations run again because what they read changed"
      ),
      duration("draftet.function.runner.wait", [:backend, :functions, :runner_wait],
        description: "Waiting for a free function runner"
      ),
      duration("draftet.function.action.wait", [:backend, :functions, :action_wait],
        tags: [:result],
        description: "Actions waiting for others of their workspace to end, started or refused"
      ),
      duration("draftet.function.turn.wait", [:backend, :functions, :turn_wait],
        tags: [:result],
        description: "Mutations waiting for others that change the same data, started or refused"
      ),
      last_value("draftet.function.runner.capacity",
        event_name: [:backend, :monitoring, :runners],
        measurement: :capacity
      ),
      last_value("draftet.function.runner.busy",
        event_name: [:backend, :monitoring, :runners],
        measurement: :busy
      ),

      # Background work
      counter("draftet.job.completed.total",
        event_name: [:endurant, :execution, :completed],
        measurement: :count,
        tags: [:workflow]
      ),
      counter("draftet.job.failed.total",
        event_name: [:endurant, :execution, :failed],
        measurement: :count,
        tags: [:workflow]
      ),
      last_value("draftet.job.cron.lag.milliseconds",
        event_name: [:endurant, :cron, :dispatch],
        measurement: :lag_ms,
        tags: [:workflow],
        description: "How late a scheduled job started"
      ),
      counter("draftet.search.indexing.total",
        event_name: [:backend, :search, :indexing],
        measurement: :count,
        tags: [:result]
      ),
      counter("draftet.push.deliveries.total",
        event_name: [:backend, :push, :delivery],
        measurement: :count,
        tags: [:platform, :result]
      ),

      # How much it's used (`Backend.Monitoring.Product`)
      last_value("draftet.product.active",
        event_name: [:backend, :product, :active],
        measurement: :count,
        tags: [:kind, :period],
        description: "People and workspaces active in the last days, 0 when few"
      ),
      last_value("draftet.product.feature.workspaces",
        event_name: [:backend, :product, :feature],
        measurement: :count,
        tags: [:feature, :period],
        description: "Workspaces that used a feature in the last days, 0 when few"
      ),
      last_value("draftet.product.size",
        event_name: [:backend, :product, :size],
        measurement: :count,
        tags: [:kind],
        description: "How much there is"
      ),

      # Resources
      duration("draftet.db.query.duration", [:backend, :repo, :query],
        measurement: :query_time,
        description: "Database queries"
      ),
      duration("draftet.db.queue.duration", [:backend, :repo, :query],
        measurement: :queue_time,
        description: "Waiting for a database connection"
      ),
      last_value("draftet.vm.memory.bytes", event_name: [:vm, :memory], measurement: :total),
      last_value("draftet.vm.run.queue",
        event_name: [:vm, :total_run_queue_lengths],
        measurement: :total
      )
    ]
  end

  defp bytes(name, event, measurement, opts) do
    sum(
      name <> ".bytes.total",
      [event_name: event, measurement: &(&1[measurement] || 0)] ++ opts
    )
  end

  # The web client's own files never reach the router.
  defp transfer_route(%{conn: %{private: %{phoenix_router: _}} = conn}), do: Handlers.route(conn)
  defp transfer_route(_metadata), do: "static"

  defp duration(name, event, opts) do
    {measurement, opts} = Keyword.pop(opts, :measurement, :duration)

    distribution(
      name <> ".seconds",
      [
        event_name: event,
        # A query without a wait has no `queue_time`. Peep adds up whole numbers only, so it gets
        # units of 10 ns and exports seconds: that factor gives the buckets round bounds.
        measurement: &System.convert_time_unit(&1[measurement] || 0, :native, 100_000_000),
        reporter_options: [peep_bucket_calculator: Buckets, peep_export_conversion_factor: 1.0e-8]
      ] ++ opts
    )
  end

  @doc false
  # A measurement that raises is never taken again: one whose process is restarting is skipped.
  def measure do
    if Process.whereis(Backend.WorkspaceDelivery.SessionRegistry) do
      sessions = Registry.count(Backend.WorkspaceDelivery.SessionRegistry)
      :telemetry.execute([:backend, :monitoring, :sessions], %{count: sessions})
    end

    :telemetry.execute([:backend, :monitoring, :runners], Backend.Functions.Runners.usage())
  catch
    :exit, _reason -> :ok
  end
end
