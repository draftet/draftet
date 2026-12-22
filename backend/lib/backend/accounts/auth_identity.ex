defmodule Backend.Accounts.AuthIdentity do
  use Ecto.Schema
  import Ecto.Changeset

  @types ~w(password oidc)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "workspace_auth_identities" do
    field :type, :string
    field :connection_id, :binary_id
    field :external_subject, :string

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :workspace_user, Backend.Accounts.WorkspaceUser
    belongs_to :connection, Backend.Accounts.OidcConnection, define_field: false
    has_one :password_credential, Backend.Accounts.PasswordCredential

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(identity, attrs) do
    identity
    |> cast(attrs, [:type, :connection_id, :external_subject])
    |> normalize_password_subject()
    |> validate_required([:workspace_id, :workspace_user_id, :type, :external_subject])
    |> validate_inclusion(:type, @types)
    |> unique_constraint([:workspace_user_id, :type, :connection_id])
    |> unique_constraint([:workspace_id, :type, :connection_id, :external_subject])
  end

  defp normalize_password_subject(changeset) do
    if get_field(changeset, :type) == "password",
      do: update_change(changeset, :external_subject, &String.downcase/1),
      else: changeset
  end
end
