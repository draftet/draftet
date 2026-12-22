defmodule Backend.WorkspaceDelivery do
  alias Backend.WorkspaceDelivery.{Dispatcher, DispatcherRegistry, Session}

  def ensure_dispatcher(workspace_id) when is_binary(workspace_id) do
    case DispatcherRegistry.lookup(workspace_id) do
      {:ok, pid, _metadata} ->
        {:ok, pid}

      :error ->
        case DynamicSupervisor.start_child(
               Backend.WorkspaceDelivery.DispatcherSupervisor,
               {Dispatcher, workspace_id}
             ) do
          {:ok, pid} -> {:ok, pid}
          {:error, reason} -> resolve_start_race(workspace_id, reason)
        end
    end
  end

  def start_session(workspace_id, user, channel_pid, after_workspace_sequence \\ nil) do
    Session.start_new(workspace_id, user, channel_pid, after_workspace_sequence)
  end

  def resume_session(session_id, workspace_id, user, channel_pid, last_sequence) do
    Session.resume(session_id, workspace_id, user, channel_pid, last_sequence)
  end

  @doc """
  Tells online sessions for `user_ids` (or `:all`) in `workspace_id` to catch up immediately
  (`pages.stale`) after an access reset (such as SCIM/OIDC group changes or large revocations).
  """
  def notify_pages_stale(workspace_id, user_ids) when is_binary(workspace_id) do
    case DispatcherRegistry.lookup(workspace_id) do
      {:ok, pid, _metadata} ->
        send(pid, {:notify_pages_stale, user_ids})
        :ok

      :error ->
        :ok
    end
  end

  defp resolve_start_race(workspace_id, reason) do
    case DispatcherRegistry.lookup(workspace_id) do
      {:ok, pid, _metadata} -> {:ok, pid}
      :error -> {:error, reason}
    end
  end
end
