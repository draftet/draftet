defmodule Backend.Repo.Migrations.IndexBlockChildren do
  use Ecto.Migration

  # Built without blocking writes to the workspace's blocks.
  @disable_ddl_transaction true
  @disable_migration_lock true

  # Finds the parents listing a block, on each insert and move of one
  # (`Backend.Operations.Apply`). Most blocks have no children and stay out of it.
  def up do
    execute "CREATE INDEX CONCURRENTLY IF NOT EXISTS blocks_children_gin_idx ON blocks USING gin (children) WHERE children <> '{}'"
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS blocks_children_gin_idx"
  end
end
