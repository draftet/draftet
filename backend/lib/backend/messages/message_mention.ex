defmodule Backend.Messages.MessageMention do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "message_mentions" do
    field :start, :integer
    field :length, :integer
    belongs_to :message, Backend.Messages.Message
    belongs_to :user, Backend.Accounts.WorkspaceUser
    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  def changeset(mention, attrs) do
    mention
    |> cast(attrs, [:message_id, :user_id, :start, :length])
    |> validate_required([:message_id, :user_id, :start, :length])
    |> validate_number(:start, greater_than_or_equal_to: 0)
    |> validate_number(:length, greater_than: 0)
    |> unique_constraint([:message_id, :user_id, :start])
  end
end
