defmodule Backend.Messages.MessageReaction do
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "message_reactions" do
    field :emoji, :string
    belongs_to :message, Backend.Messages.Message
    belongs_to :user, Backend.Accounts.WorkspaceUser
    belongs_to :custom_emoji, Backend.Emojis.CustomEmoji
    timestamps(updated_at: false, type: :utc_datetime_usec)
  end
end
