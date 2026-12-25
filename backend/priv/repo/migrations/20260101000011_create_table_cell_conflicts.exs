defmodule Backend.Repo.Migrations.CreateTableCellConflicts do
  use Ecto.Migration

  def change do
    # No references to the row, field or table: the value a person entered outlives them.
    create table(:table_cell_conflicts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all), null: false
      add :table_id, :uuid, null: false
      add :row_id, :uuid, null: false
      add :field_id, :uuid, null: false
      add :field_type, :text, null: false
      add :value, :map, null: false
      add :base, :map, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:table_cell_conflicts, [:user_id, :row_id, :field_id])
    create index(:table_cell_conflicts, [:workspace_id])
  end
end
