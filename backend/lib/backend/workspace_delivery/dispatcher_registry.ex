defmodule Backend.WorkspaceDelivery.DispatcherRegistry do
  @scope :workspace_dispatchers

  def lookup(workspace_id) when is_binary(workspace_id) do
    case :syn.lookup(@scope, workspace_id) do
      {pid, metadata} -> {:ok, pid, metadata}
      :undefined -> :error
    end
  end

  def register(workspace_id, pid, owner_epoch)
      when is_binary(workspace_id) and is_pid(pid) and is_integer(owner_epoch) do
    :syn.register(@scope, workspace_id, pid, %{
      owner_epoch: owner_epoch,
      node: node(pid)
    })
  end
end
