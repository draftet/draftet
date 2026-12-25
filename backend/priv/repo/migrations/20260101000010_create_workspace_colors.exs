defmodule Backend.Repo.Migrations.CreateWorkspaceColors do
  use Ecto.Migration

  def change do
    create table(:workspace_colors, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :color, :text, null: false
      add :position, :integer, null: false
      add :archived_at, :utc_datetime_usec
      add :created_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:workspace_colors, [:workspace_id])

    # An archived color doesn't hold on to its name.
    create unique_index(:workspace_colors, ["workspace_id", "lower(name)"],
             name: :workspace_colors_live_name_index,
             where: "archived_at IS NULL"
           )
  end
end
