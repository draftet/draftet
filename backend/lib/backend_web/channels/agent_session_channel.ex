defmodule BackendWeb.AgentSessionChannel do
  @moduledoc """
  What of an open session doesn't go through the workspace's events: `activity` as the agent
  streams a running one (`Backend.Agents.stream_agent_activity/4`). Joining answers with those
  streaming now.

  Whether the user still sees the session is checked again before what streams goes out, at most
  every few seconds: one who no longer can is let go.

  The session and its activities as they are written come as `agent_session.updated` and
  `agent_activity.updated` through the workspace channel.
  """
  use Phoenix.Channel

  alias Backend.Agents

  @recheck_ms 5_000

  intercept ["activity"]

  @impl true
  def join("agent_session:" <> session_id, _payload, socket) do
    case Agents.fetch_visible_session(socket.assigns.current_user, session_id) do
      {:ok, session} ->
        {:ok, %{activities: Agents.streamed_activities(session)},
         socket |> assign(:session_id, session.id) |> assign(:checked_at, now())}

      _ ->
        {:error, %{reason: "unauthorized"}}
    end
  end

  @impl true
  def handle_out("activity", payload, socket) do
    cond do
      now() - socket.assigns.checked_at < @recheck_ms ->
        push(socket, "activity", payload)
        {:noreply, socket}

      match?(
        {:ok, _},
        Agents.fetch_visible_session(socket.assigns.current_user, socket.assigns.session_id)
      ) ->
        push(socket, "activity", payload)
        {:noreply, assign(socket, :checked_at, now())}

      true ->
        {:stop, :normal, socket}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
