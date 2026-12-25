defmodule BackendWeb.MetricsController do
  use BackendWeb, :controller

  def show(conn, _params) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, Backend.Monitoring.Metrics.export())
  end
end
