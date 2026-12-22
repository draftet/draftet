defmodule Backend.Repo.Migrations.CreateExtensionsAndTypes do
  use Ecto.Migration

  def up do
    execute "CREATE EXTENSION IF NOT EXISTS citext"
    execute "CREATE EXTENSION IF NOT EXISTS pgcrypto"
    execute "CREATE EXTENSION IF NOT EXISTS pg_trgm"
    execute "CREATE EXTENSION IF NOT EXISTS btree_gin"

    execute """
    CREATE TYPE block_type AS ENUM (
      'page', 'table', 'table_view', 'text', 'heading_1', 'heading_2', 'heading_3', 'heading_4', 'bullet_list', 'numbered_list', 'todo', 'quote', 'code', 'divider', 'callout', 'conversation', 'image', 'agent', 'database_view', 'html', 'app', 'app_embed', 'embed', 'file'
    )
    """

    execute """
    CREATE TYPE table_field_type AS ENUM (
      'title', 'text', 'number', 'boolean', 'datetime', 'select', 'relation', 'rollup', 'multi_select', 'status', 'created_time', 'created_by', 'last_edited_time', 'unique_id', 'person', 'file'
    )
    """

    execute """
    CREATE TYPE table_row_index_doc AS (
      row_id uuid,
      table_id uuid,
      live boolean,
      cell_values jsonb,
      row_fields jsonb,
      rank bigint
    )
    """

    execute """
    CREATE OR REPLACE FUNCTION uuid_array_is_unique(input_values uuid[])
     RETURNS boolean
     LANGUAGE sql
     IMMUTABLE PARALLEL SAFE
    AS $function$
      SELECT cardinality(input_values) =
        (SELECT count(DISTINCT item) FROM unnest(input_values) AS item)
    $function$
    """
  end

  def down do
    execute "DROP FUNCTION IF EXISTS uuid_array_is_unique(uuid[])"
    execute "DROP TYPE IF EXISTS table_row_index_doc"
    execute "DROP TYPE IF EXISTS table_field_type"
    execute "DROP TYPE IF EXISTS block_type"
    execute "DROP EXTENSION IF EXISTS btree_gin"
    execute "DROP EXTENSION IF EXISTS pg_trgm"
    execute "DROP EXTENSION IF EXISTS pgcrypto"
    execute "DROP EXTENSION IF EXISTS citext"
  end
end
