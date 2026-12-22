defmodule Backend.Sidebar.Item do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "sidebar_items" do
    field :rank, :string
    field :added_at, :utc_datetime_usec

    belongs_to :section, Backend.Sidebar.Section
    belongs_to :page, Backend.Blocks.Block, foreign_key: :page_block_id

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(item, attrs) do
    item
    |> cast(attrs, [:id, :section_id, :page_block_id, :rank, :added_at])
    |> validate_required([:section_id, :page_block_id, :rank, :added_at])
    |> unique_constraint([:section_id, :page_block_id])
  end
end
