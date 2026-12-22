defmodule Backend.Emojis do
  @moduledoc """
  A workspace's custom emoji. Everyone in the workspace sees them; owners and members add them;
  the one who added an emoji or a workspace manager deletes it.
  """
  import Ecto.Query

  alias Backend.{Authz, Files, Repo}
  alias Backend.Emojis.CustomEmoji
  alias Backend.Workspaces.Workspace

  def list(workspace_id) do
    Repo.all(
      from emoji in CustomEmoji, where: emoji.workspace_id == ^workspace_id, order_by: emoji.name
    )
  end

  def can_add?(user), do: user.account_type in ["owner", "member"] and user.status == "active"

  def can_delete?(user, %CustomEmoji{} = emoji) do
    emoji.created_by == user.id or
      Authz.can?(user, :manage_workspace, Repo.get!(Workspace, emoji.workspace_id))
  end

  def create(user, name, %Plug.Upload{} = upload) do
    workspace = %{id: user.workspace_id}

    changeset =
      CustomEmoji.changeset(%CustomEmoji{workspace_id: user.workspace_id}, %{name: name})

    # Check the name before storing the image.
    with {:ok, _valid} <- Ecto.Changeset.apply_action(changeset, :insert),
         {:ok, asset} <- Files.create_image_asset(workspace, user, upload) do
      changeset
      |> Ecto.Changeset.change(file_asset_id: asset.id, created_by: user.id)
      |> Repo.insert()
      |> case do
        {:ok, emoji} ->
          {:ok, emoji}

        {:error, changeset} ->
          Files.delete_unreferenced(asset)
          {:error, changeset}
      end
    end
  end

  def delete(%CustomEmoji{} = emoji) do
    asset = Files.get_asset!(emoji.file_asset_id)
    Repo.delete!(emoji)
    Files.delete_unreferenced(asset)
    :ok
  end

  @doc "Whether the file is a custom emoji of the workspace, which everyone in it may see."
  def file_in_use?(asset_id) do
    Repo.exists?(from emoji in CustomEmoji, where: emoji.file_asset_id == ^asset_id)
  end

  def serialize(%CustomEmoji{} = emoji) do
    %{
      id: emoji.id,
      name: emoji.name,
      fileAssetId: emoji.file_asset_id,
      createdBy: emoji.created_by
    }
  end
end
