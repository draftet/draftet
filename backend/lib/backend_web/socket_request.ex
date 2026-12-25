defmodule BackendWeb.SocketRequest do
  @moduledoc """
  A request over the workspace socket, answered in a process of its own: what `Plug.RequestId`,
  `Plug.Telemetry` and Phoenix's error pages do for one over HTTP. Its answer is a channel reply,
  `{:ok, body}` or `{:error, body}` with the HTTP status it stands for as `httpStatus`.
  """

  require Logger

  alias Backend.Monitoring
  alias BackendWeb.SocketTransfer

  # A device whose edit is refused may drop it, so that is worth knowing of.
  @edits ~w(transactions:submit page:offline_merge)
  @slow_ms 5_000

  def run(event, user, fun) when is_function(fun, 0) do
    request_id = Monitoring.begin()
    Monitoring.identify(user)
    SocketTransfer.answering(event)
    started = System.monotonic_time()

    {result, reply} =
      Monitoring.span("socket #{event}", %{"draftet.request_id": request_id}, fn ->
        try do
          reply = fun.()
          {result(event, reply), reply}
        rescue
          error ->
            Logger.error("#{event} failed: " <> Exception.format(:error, error, __STACKTRACE__))
            OpenTelemetry.Tracer.set_status(:error, "")
            {"error", {:error, failure(event, request_id)}}
        end
      end)

    duration = System.monotonic_time() - started

    :telemetry.execute([:backend, :socket_request, :stop], %{duration: duration}, %{
      event: event,
      result: result
    })

    log(event, reply, result, System.convert_time_unit(duration, :native, :millisecond))
    reply
  end

  defp result("page:offline_merge", {:ok, %{status: status}}), do: status
  defp result(_event, {:ok, _body}), do: "ok"
  defp result(_event, {:error, _body}), do: "refused"

  defp failure("fn:" <> _, request_id),
    do: %{error: "The mutation failed", httpStatus: 500, requestId: request_id}

  defp failure(_event, request_id) do
    %{
      status: "error",
      error: "Internal server error",
      httpStatus: 500,
      requestId: request_id
    }
  end

  # `BackendWeb.EditingRequests` logged why.
  defp log("transactions:submit", {:error, %{httpStatus: 400}}, _result, _ms), do: :ok

  defp log(event, {:error, body}, "refused", _ms) when event in @edits,
    do: Logger.warning("#{event} refused: #{body[:httpStatus]} #{body[:code]}")

  # An app's function may take its time.
  defp log("fn:" <> _, _reply, _result, _ms), do: :ok

  defp log(event, _reply, _result, ms) when ms >= @slow_ms,
    do: Logger.warning("slow request, #{ms} ms: #{event}")

  defp log(_event, _reply, _result, _ms), do: :ok
end
