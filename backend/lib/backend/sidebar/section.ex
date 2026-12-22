defmodule Backend.Sidebar.Section do
  use Ecto.Schema
  import Ecto.Changeset

  @kinds ~w(private favorites)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "sidebar_sections" do
    field :kind, :string
    field :title, :string
    field :rank, :string
    field :collapsed, :boolean, default: false

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :user, Backend.Accounts.WorkspaceUser
    has_many :items, Backend.Sidebar.Item

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(section, attrs) do
    section
    |> cast(attrs, [:workspace_id, :user_id, :kind, :title, :rank, :collapsed])
    |> validate_required([:workspace_id, :user_id, :kind, :title, :rank, :collapsed])
    |> validate_inclusion(:kind, @kinds)
    |> unique_constraint([:workspace_id, :user_id, :kind])
  end
end
