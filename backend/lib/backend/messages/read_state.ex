defmodule Backend.Messages.ReadState do
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "conversation_read_states" do
    field :last_read_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :conversation, Backend.Messages.Conversation
    belongs_to :user, Backend.Accounts.WorkspaceUser
    belongs_to :last_read_message, Backend.Messages.Message

    timestamps(type: :utc_datetime_usec)
  end
end
