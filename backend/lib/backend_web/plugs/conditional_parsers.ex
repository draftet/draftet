defmodule BackendWeb.Plugs.ConditionalParsers do
  @moduledoc """
  Wraps `Plug.Parsers` while bypassing body parsing for raw streaming local file uploads
  (`PUT /api/files/uploads/:id`), so large or arbitrary payloads (including JSON/form files)
  stream straight to disk without hitting parser caps or consuming the request body.
  """
  @behaviour Plug

  @impl true
  def init(opts), do: Plug.Parsers.init(opts)

  @impl true
  def call(%Plug.Conn{method: "PUT", path_info: ["api", "files", "uploads", _id]} = conn, _opts) do
    Plug.Conn.fetch_query_params(conn)
  end

  def call(conn, opts), do: Plug.Parsers.call(conn, opts)
end
