defmodule Backend.Messages.Conversation do
  use Ecto.Schema
  import Ecto.Changeset

  @kinds ~w(channel message_thread)
  @parent_types ~w(workspace message)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "conversations" do
    field :kind, :string
    field :parent_type, :string
    field :parent_id, :binary_id
    field :permission_mode, :string, default: "inherit"

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :space, Backend.Permissions.Space
    belongs_to :parent_conversation, __MODULE__
    belongs_to :parent_message, Backend.Messages.Message
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(conversation, attrs) do
    conversation
    |> cast(attrs, [
      :id,
      :workspace_id,
      :space_id,
      :kind,
      :parent_type,
      :parent_id,
      :parent_conversation_id,
      :parent_message_id,
      :permission_mode
    ])
    |> validate_required([
      :workspace_id,
      :space_id,
      :kind,
      :parent_type,
      :parent_id,
      :permission_mode
    ])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:parent_type, @parent_types)
    |> validate_inclusion(:permission_mode, ["inherit", "restricted"])
    |> validate_parent_shape()
    |> unique_constraint(:parent_id, name: :conversations_unique_message_thread_parent_idx)
  end

  def system_changeset(conversation, attrs) do
    trusted_fields = [
      :id,
      :workspace_id,
      :space_id,
      :parent_id,
      :parent_conversation_id,
      :parent_message_id,
      :created_by
    ]

    {trusted, editable} = Map.split(attrs, trusted_fields)

    conversation
    |> change(trusted)
    |> changeset(editable)
  end

  defp validate_parent_shape(changeset) do
    kind = get_field(changeset, :kind)
    parent_type = get_field(changeset, :parent_type)

    case {kind, parent_type} do
      {"channel", "workspace"} -> changeset
      {"message_thread", "message"} -> changeset
      _ -> add_error(changeset, :parent_type, "does not match conversation kind")
    end
  end
end
