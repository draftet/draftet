defmodule Backend.Monitoring.Handlers do
  @moduledoc """
  Logs and spans made from `:telemetry` events: HTTP requests, database queries, joined channels
  and background jobs.

  The spans are made here rather than by OpenTelemetry's packages for Phoenix, Bandit and Ecto:
  those export query strings, which carry session tokens and login codes, and database errors,
  which carry content.
  """

  require Logger
  require OpenTelemetry.Tracer, as: Tracer

  alias Backend.Monitoring

  @slow_query_ms 2_000
  @span {__MODULE__, :request_span}

  @events [
    [:phoenix, :endpoint, :start],
    [:phoenix, :endpoint, :stop],
    [:phoenix, :channel_joined],
    [:backend, :repo, :query],
    [:endurant, :execution, :failed],
    [:endurant, :execution, :workflow_errored]
  ]

  def attach do
    :telemetry.attach_many(__MODULE__, @events, &__MODULE__.handle/4, nil)
  end

  @doc false
  # A connection's process serves many requests: each starts without the last one's user.
  # Trace headers aren't followed: anyone can send them.
  def handle([:phoenix, :endpoint, :start], _measurements, %{conn: conn}, _config) do
    Monitoring.clear()
    OpenTelemetry.Ctx.clear()

    unless polled?(conn) do
      span =
        Tracer.start_span("HTTP #{conn.method}", %{
          kind: :server,
          attributes: %{
            "http.request.method": conn.method,
            "draftet.request_id": Monitoring.request_id() || ""
          }
        })

      Tracer.set_current_span(span)
      Process.put(@span, span)
    end
  end

  def handle([:phoenix, :endpoint, :stop], _measurements, %{conn: conn}, _config) do
    if span = Process.delete(@span) do
      route = route(conn)
      OpenTelemetry.Span.update_name(span, "#{conn.method} #{route}")

      OpenTelemetry.Span.set_attributes(span, %{
        "http.route": route,
        "http.response.status_code": conn.status
      })

      if is_integer(conn.status) and conn.status >= 500,
        do: OpenTelemetry.Span.set_status(span, OpenTelemetry.status(:error, ""))

      OpenTelemetry.Span.end_span(span)
      OpenTelemetry.Ctx.clear()
    end
  end

  # In the channel's own process.
  def handle([:phoenix, :channel_joined], _measurements, %{socket: socket}, _config) do
    case socket.assigns do
      %{current_user: %{} = user} -> Monitoring.identify(user)
      %{agent_user: %{} = user} -> Monitoring.identify(user)
      _ -> :ok
    end
  end

  def handle([:backend, :repo, :query], measurements, metadata, _config) do
    query_ms = System.convert_time_unit(measurements[:query_time] || 0, :native, :millisecond)

    # Values are parameters, which aren't logged.
    if query_ms >= @slow_query_ms,
      do: Logger.warning("slow query, #{query_ms} ms: #{String.slice(metadata.query, 0, 500)}")

    # Only as part of something traced: the server's own upkeep would be traces of one query.
    if OpenTelemetry.Span.is_recording(Tracer.current_span_ctx()) do
      stop = :opentelemetry.timestamp()

      span =
        Tracer.start_span("db #{metadata[:source] || "query"}", %{
          kind: :client,
          start_time: stop - measurements.total_time,
          attributes: %{
            "db.system.name": "postgresql",
            "db.query.text": String.slice(metadata.query, 0, 2_000),
            "db.queue_ms":
              System.convert_time_unit(measurements[:queue_time] || 0, :native, :microsecond) /
                1000
          }
        })

      if match?({:error, _}, metadata.result),
        do: OpenTelemetry.Span.set_status(span, OpenTelemetry.status(:error, ""))

      OpenTelemetry.Span.end_span(span, stop)
    end
  end

  # Its last attempt failed, or the server running it went away too often.
  def handle([:endurant, :execution, :failed], _measurements, metadata, _config) do
    Logger.error("job gave up: #{metadata[:workflow]} (#{metadata[:error_kind]})")
  end

  def handle([:endurant, :execution, :workflow_errored], measurements, metadata, _config) do
    Logger.error(
      "job broke outside its steps: #{metadata[:workflow]} (#{metadata[:error_kind]}), " <>
        "attempt #{measurements[:attempt]}"
    )
  end

  @doc "Whether a request is one that monitoring itself makes every few seconds: no log, no trace."
  def polled?(%{path_info: ["api", "health"]}), do: true
  def polled?(%{path_info: ["internal", "metrics"]}), do: true
  def polled?(_conn), do: false

  @doc "The route a request took, e.g. `/api/pages/:id`: never its path, which holds ids."
  def route(conn) do
    with %{phoenix_router: router} <- conn.private,
         %{route: route} <-
           Phoenix.Router.route_info(router, conn.method, conn.request_path, conn.host) do
      route
    else
      _ -> "unmatched"
    end
  end
end
