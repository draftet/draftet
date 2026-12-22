defmodule BackendWeb.PageSyncController do
  @moduledoc """
  Catching up and loading pages over HTTP (`Backend.PageSync`), for clients without the workspace
  channel, such as an app woken in the background. Same answers as `pages:catch_up` and
  `page:load` on the channel.
  """

  use BackendWeb, :controller

  alias BackendWeb.EditingRequests

  def catch_up(conn, params),
    do: respond(conn, EditingRequests.catch_up(params, conn.assigns.current_user))

  def load(conn, %{"page_id" => page_id} = params),
    do:
      respond(
        conn,
        EditingRequests.load_page(page_id, params["since"], conn.assigns.current_user)
      )

  defp respond(conn, {:ok, body}), do: json(conn, body)
  defp respond(conn, {:error, status, body}), do: conn |> put_status(status) |> json(body)
end
