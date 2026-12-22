defmodule Backend.Blocks.Properties.Image do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :fileAssetId, :binary_id
    field :caption, :string, default: ""
    field :altText, :string, default: ""
    # Percentage of the page column (`20..250`); `nil` uses natural width up to 100%, `> 100` breaks out wider.
    field :width, :integer
  end

  def changeset(properties, attrs) do
    properties
    |> cast(attrs, [:fileAssetId, :caption, :altText, :width])
    |> validate_change(:fileAssetId, fn :fileAssetId, value ->
      case Ecto.UUID.cast(value) do
        {:ok, _uuid} -> []
        :error -> [fileAssetId: "must be a UUID"]
      end
    end)
    |> validate_length(:caption, max: 2_000)
    |> validate_length(:altText, max: 2_000)
    |> validate_number(:width, greater_than_or_equal_to: 20, less_than_or_equal_to: 250)
    |> reject_unknown_keys(attrs)
  end

  defp reject_unknown_keys(changeset, attrs) do
    # captionEnabled was briefly persisted; accept it so old offline edits can converge.
    unknown = Map.keys(attrs) -- ~w(fileAssetId caption altText width captionEnabled)

    if unknown == [],
      do: changeset,
      else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
  end
end
