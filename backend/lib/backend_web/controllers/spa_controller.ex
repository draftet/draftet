defmodule BackendWeb.SpaController do
  @moduledoc """
  Serves the built single-page web client from `priv/static/index.html` for client-side routes.
  Unmatched API, auth, asset, and socket paths still return 404 instead of falling back to HTML.
  """

  use BackendWeb, :controller

  @reserved_prefixes ~w(api auth scim internal .well-known assets socket agent-socket)

  def index(conn, _params) do
    case conn.path_info do
      [prefix | _] when prefix in @reserved_prefixes ->
        conn
        |> put_status(:not_found)
        |> put_resp_content_type("application/json")
        |> send_resp(404, Jason.encode!(%{error: "not_found"}))

      _ ->
        serve_index(conn)
    end
  end

  defp serve_index(conn) do
    index_path = Application.app_dir(:backend, "priv/static/index.html")

    if File.exists?(index_path) do
      conn
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_content_type("text/html; charset=utf-8")
      |> send_file(200, index_path)
    else
      conn
      |> put_resp_content_type("text/html; charset=utf-8")
      |> send_resp(200, "<!doctype html><title>Backend API</title><p>Backend API</p>")
    end
  end
end
