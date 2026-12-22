defmodule Backend.Blocks.Properties.File do
  @moduledoc "A general file attachment block on a page (`fileAssetId` + optional `caption`)."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :fileAssetId, :binary_id
    field :caption, :string, default: ""
  end

  def changeset(properties, attrs) do
    properties
    |> cast(attrs, [:fileAssetId, :caption])
    |> validate_change(:fileAssetId, fn :fileAssetId, value ->
      case Ecto.UUID.cast(value) do
        {:ok, _uuid} -> []
        :error -> [fileAssetId: "must be a UUID"]
      end
    end)
    |> validate_length(:caption, max: 2_000)
    |> reject_unknown_keys(attrs)
  end

  defp reject_unknown_keys(changeset, attrs) do
    unknown = Map.keys(attrs) -- ~w(fileAssetId caption)

    if unknown == [],
      do: changeset,
      else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
  end
end
