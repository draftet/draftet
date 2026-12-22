defmodule Backend.Notifications.VapidKey do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}

  schema "push_vapid_keys" do
    field :public_key, :string
    field :private_key, :string
    field :subject, :string

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(key, attrs) do
    key
    |> cast(attrs, [:id, :public_key, :private_key, :subject])
    |> validate_required([:id, :public_key, :private_key, :subject])
  end
end
