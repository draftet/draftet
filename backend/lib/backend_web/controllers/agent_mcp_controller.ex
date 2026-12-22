defmodule BackendWeb.AgentMcpController do
  @moduledoc """
  The workspace's tools as an MCP server (Streamable HTTP, JSON answers, no server-sent events)
  for programs acting as agents, with their access token (`BackendWeb.AgentApiAuth`). Tools act
  as the agent (`Backend.Agents.Tools`); `N-Session-Id` names the session a change is for, and
  limits the agent to what that session's person may do too.
  """
  use BackendWeb, :controller

  alias Backend.Agents
  alias Backend.Agents.Tools

  def handle(conn, %{"id" => id, "method" => method} = message) do
    case check_rate_limit(conn) do
      :ok ->
        case result(method, message["params"] || %{}, conn) do
          {:ok, result} ->
            json(conn, %{jsonrpc: "2.0", id: id, result: result})

          {:error, code, text} ->
            json(conn, %{jsonrpc: "2.0", id: id, error: %{code: code, message: text}})
        end

      {:error, :rate_limited, retry_after} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> put_status(:too_many_requests)
        |> json(%{
          jsonrpc: "2.0",
          id: id,
          error: %{code: -32029, message: "Rate limit exceeded; retry after #{retry_after}s"}
        })
    end
  end

  # Notifications and answers need no reply.
  def handle(conn, _message) do
    case check_rate_limit(conn) do
      :ok ->
        send_resp(conn, 202, "")

      {:error, :rate_limited, retry_after} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> send_resp(:too_many_requests, "")
    end
  end

  defp check_rate_limit(conn) do
    case conn.assigns[:agent] do
      %{workspace_id: workspace_id, id: agent_id} ->
        Backend.RateLimit.check(workspace_id, :mcp, "agent:#{agent_id}")

      _ ->
        :ok
    end
  end

  # No stream of messages from the server, and no session to end.
  def unsupported(conn, _params), do: send_resp(conn, 405, "")

  defp result("initialize", params, conn) do
    agent = conn.assigns.agent

    mode_note =
      case agent && agent.access_mode do
        "owner_read" ->
          "Access mode: read-only (up to your owner's permissions). Direct writes and suggestions are disabled."

        "owner_suggest" ->
          "Access mode: suggest-only (read up to your owner's permissions; propose page edits using `suggest_page_changes`)."

        "owner_edit" ->
          "Access mode: personal read & edit (up to your owner's permissions; edits show as authored by you in history)."

        _ ->
          "Access mode: shared team agent (only explicitly shared pages, tables, spaces, and groups)."
      end

    instructions =
      [mode_note, agent && String.trim(agent.instructions || "")]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join("\n\n")

    {:ok,
     %{
       protocolVersion: params["protocolVersion"] || "2025-06-18",
       capabilities: %{tools: %{}},
       serverInfo: %{name: "draftet", version: "0.1"},
       instructions: instructions
     }}
  end

  defp result("ping", _params, _conn), do: {:ok, %{}}

  defp result("tools/list", _params, conn),
    do: {:ok, %{tools: Tools.list(in_session?: session(conn) != nil)}}

  defp result("tools/call", %{"name" => name} = params, conn) do
    case Tools.call(
           conn.assigns.agent,
           conn.assigns.agent_user,
           session(conn),
           name,
           params["arguments"]
         ) do
      {:ok, text} -> {:ok, %{content: [%{type: "text", text: text}], isError: false}}
      {:error, text} -> {:ok, %{content: [%{type: "text", text: text}], isError: true}}
    end
  end

  defp result(method, _params, _conn), do: {:error, -32601, "Method not found: #{method}"}

  # A session that isn't the agent's allows nothing, rather than all the agent may do.
  defp session(conn) do
    case get_req_header(conn, "draftet-session-id") do
      [] ->
        nil

      [id | _] ->
        case Agents.agent_session(conn.assigns.agent, id) do
          {:ok, session} -> session
          _ -> :unknown
        end
    end
  end
end
