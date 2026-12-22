defmodule Backend.Workspaces.Workspace do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "workspaces" do
    field :name, :string
    field :slug, :string
    field :authentication_policy, :string, default: "password_or_sso"
    field :history_settings, :map, default: %{}
    field :trash_retention_days, :integer, default: 30
    field :limits, :map, default: %{}
    field :state, :string, default: "active"
    field :theme, :map

    has_many :workspace_users, Backend.Accounts.WorkspaceUser
    has_many :oidc_connections, Backend.Accounts.OidcConnection
    has_many :spaces, Backend.Permissions.Space

    timestamps(type: :utc_datetime_usec)
  end

  def authentication_policy_changeset(workspace, attrs) do
    workspace
    |> cast(attrs, [:authentication_policy])
    |> validate_required([:authentication_policy])
    |> validate_inclusion(:authentication_policy, ["password_or_sso", "sso_required"])
    |> check_constraint(:authentication_policy,
      name: :workspaces_authentication_policy_check
    )
  end

  def changeset(workspace, attrs) do
    workspace
    |> cast(attrs, [:name, :slug])
    |> maybe_put_slug()
    |> validate_required([:name, :slug])
    |> validate_format(:slug, ~r/^[a-z0-9]+(?:-[a-z0-9]+)*$/,
      message: "must contain lowercase letters, numbers, and single hyphens"
    )
    |> validate_length(:slug, min: 2, max: 80)
    |> unique_constraint(:slug)
  end

  defp maybe_put_slug(changeset) do
    if get_field(changeset, :slug) do
      changeset
    else
      name = get_field(changeset, :name) || "workspace"

      base =
        name
        |> String.downcase()
        |> String.replace(~r/[^a-z0-9]+/u, "-")
        |> String.trim("-")

      put_change(changeset, :slug, "#{base}-#{Ecto.UUID.generate() |> String.slice(0, 8)}")
    end
  end
end
