defmodule Backend.Accounts.WorkspaceUser do
  use Ecto.Schema
  import Ecto.Changeset

  @account_types ~w(owner member guest agent app)
  @sources ~w(manual invite scim sso)
  @statuses ~w(invited active suspended removed)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "workspace_users" do
    field :name, :string
    field :email, :string
    field :avatar, :string
    field :external_id, :string
    field :account_type, :string, default: "member"
    field :source, :string, default: "manual"
    field :status, :string, default: "active"
    field :joined_at, :utc_datetime_usec
    field :confirmed_at, :utc_datetime_usec
    field :theme, :map
    field :sidebar_layout, :map

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :inviter, __MODULE__, foreign_key: :invited_by_id
    has_many :auth_identities, Backend.Accounts.AuthIdentity
    has_many :sessions, Backend.Accounts.WorkspaceSession

    timestamps(type: :utc_datetime_usec)
  end

  def registration_changeset(workspace_user, attrs) do
    workspace_user
    |> cast(attrs, [
      :name,
      :email,
      :avatar,
      :external_id,
      :account_type,
      :source,
      :status,
      :joined_at,
      :confirmed_at
    ])
    |> validate_required([:workspace_id, :name, :email, :account_type, :source, :status])
    |> validate_email()
    |> validate_length(:external_id, max: 256)
    |> validate_inclusion(:account_type, @account_types)
    |> validate_inclusion(:source, @sources)
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint([:workspace_id, :email])
    |> unique_constraint([:workspace_id, :external_id],
      name: :workspace_users_workspace_external_id_index
    )
  end

  def changeset(workspace_user, attrs), do: registration_changeset(workspace_user, attrs)

  defp validate_email(changeset) do
    changeset
    |> update_change(:email, &String.downcase/1)
    |> validate_format(:email, ~r/^[^\s]+@[^\s]+$/, message: "must have the @ sign and no spaces")
    |> validate_length(:email, max: 160)
  end
end
