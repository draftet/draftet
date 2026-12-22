defmodule BackendWeb.SearchController do
  use BackendWeb, :controller

  require Logger

  alias Backend.{Authz, RateLimit, Repo, Search}
  alias Backend.Workspaces.Workspace

  def index(conn, %{"workspace_id" => workspace_id} = params) do
    with {:ok, uuid} <- Ecto.UUID.cast(workspace_id),
         %Workspace{} = workspace <- Repo.get(Workspace, uuid),
         true <- Authz.can?(conn.assigns.current_user, :view, workspace),
         :ok <- RateLimit.check(workspace.id, :search, conn.assigns.current_user.id) do
      query = Map.get(params, "q", "")

      kinds =
        case params["kinds"] do
          raw when is_binary(raw) and raw != "" ->
            raw |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

          list when is_list(list) ->
            list

          _ ->
            nil
        end

      limit =
        case params["limit"] do
          raw when is_binary(raw) ->
            case Integer.parse(raw) do
              {n, ""} -> n
              _ -> 20
            end

          n when is_integer(n) ->
            n

          _ ->
            20
        end

      opts = [kinds: kinds, space_id: params["spaceId"], limit: limit]

      case Search.search(conn.assigns.current_user, workspace.id, query, opts) do
        {:ok, results} ->
          json(conn, %{
            query: String.trim(query),
            backend: Search.backend().name(),
            results: results
          })

        {:error, reason} ->
          Logger.warning("Search query failed for workspace #{workspace.id}: #{inspect(reason)}")

          conn
          |> put_status(:service_unavailable)
          |> json(%{status: "error", error: "search_unavailable"})
      end
    else
      {:error, :rate_limited, retry_after} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> put_status(:too_many_requests)
        |> json(%{status: "error", error: "rate_limited", retryAfter: retry_after})

      false ->
        conn |> put_status(:forbidden) |> json(%{status: "error", error: "forbidden"})

      _ ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "not_found"})
    end
  end
end
