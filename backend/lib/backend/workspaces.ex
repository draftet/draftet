defmodule Backend.Workspaces do
  import Ecto.Query

  alias Backend.{Permissions, Repo}
  alias Backend.Accounts.WorkspaceUser
  alias Backend.Workspaces.Workspace

  def get_workspace!(id), do: Repo.get!(Workspace, id)

  def get_workspace_by_identifier(identifier) when is_binary(identifier) do
    Repo.one(
      from workspace in Workspace,
        where: workspace.slug == ^identifier or fragment("?::text", workspace.id) == ^identifier,
        limit: 1
    )
  end

  def create_workspace!(attrs) do
    name = Map.get(attrs, :name, Map.get(attrs, "name"))
    slug = Map.get(attrs, :slug) || Map.get(attrs, "slug") || generated_slug(name)

    Repo.transaction(fn ->
      workspace = %Workspace{} |> Workspace.changeset(%{name: name, slug: slug}) |> Repo.insert!()
      Permissions.bootstrap_workspace!(workspace)
      workspace
    end)
    |> unwrap_transaction!()
  end

  def list_effective_users(%Workspace{} = workspace) do
    Repo.all(
      from workspace_user in WorkspaceUser,
        where: workspace_user.workspace_id == ^workspace.id and workspace_user.status == "active",
        order_by: [asc: workspace_user.name, asc: workspace_user.email, asc: workspace_user.id]
    )
  end

  def owner?(workspace_user_id, workspace_id) do
    Repo.exists?(
      from workspace_user in WorkspaceUser,
        where:
          workspace_user.id == ^workspace_user_id and workspace_user.workspace_id == ^workspace_id and
            workspace_user.status == "active" and workspace_user.account_type == "owner"
    )
  end

  defp generated_slug(name) do
    base =
      name
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "-")
      |> String.trim("-")
      |> case do
        "" -> "workspace"
        value -> value
      end

    "#{base}-#{Ecto.UUID.generate() |> String.slice(0, 8)}"
  end

  defp unwrap_transaction!({:ok, value}), do: value
  defp unwrap_transaction!({:error, reason}), do: raise(inspect(reason))
end
