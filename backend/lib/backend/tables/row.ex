defmodule Backend.Tables.Row do
  @moduledoc """
  A table's row (`table_rows`): its place in the table's order (`rank`), its unique ID
  (`number`), its title, its cells (`Backend.Tables.RowValues`), its places in views sorted by
  hand (`positions`, view id => rank) and who made and last edited it. Its page is the block
  with the same id.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id
  schema "table_rows" do
    field :rank, :integer
    field :number, :integer
    field :title, :string, default: ""
    field :cell_values, :map, default: %{}
    field :cell_edits, :map, default: %{}
    field :positions, :map, default: %{}
    field :restricted, :boolean, default: false
    field :alive, :boolean, default: true
    field :deleted_at, :utc_datetime_usec
    field :deleted_by, :binary_id
    field :created_at, :utc_datetime_usec
    field :updated_at, :utc_datetime_usec
    field :version, :integer, default: 1
    field :workspace_id, :binary_id
    field :table_id, :binary_id
    field :created_by, :binary_id
    field :updated_by, :binary_id
    # The row's page, when read with it (`Backend.Tables.RowQuery`).
    field :page, :any, virtual: true
  end
end
