defmodule Backend.Tables.CellConflict do
  @moduledoc "A value that lost to another edit of its cell (`Backend.Tables.CellConflicts`)."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "table_cell_conflicts" do
    field :workspace_id, :binary_id
    field :user_id, :binary_id
    field :table_id, :binary_id
    field :row_id, :binary_id
    field :field_id, :binary_id
    field :field_type, :string
    # Wire values, wrapped (`%{"value" => ...}`) as they may be anything JSON holds.
    field :value, :map
    field :base, :map
    timestamps(type: :utc_datetime_usec)
  end
end
