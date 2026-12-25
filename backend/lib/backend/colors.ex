defmodule Backend.Colors do
  @moduledoc """
  The colors of tags, statuses, text, highlights, callouts and icons, stored as one string:

  - a built-in color's name: `"blue"`
  - a color of the workspace's palette: `"ws:<id>"` (`Backend.Workspaces.Palette`)
  - any other color: `"#e11d48"`

  Only the format is checked. Clients show a workspace color they don't know, e.g. in content
  copied from another workspace, as gray. `apps/web/src/colors.mjs` and the text CRDT's
  `valid_color` (`native/text_crdt_nif`) read the same format.
  """
  import Ecto.Changeset

  @names ~w(gray brown orange yellow green blue purple pink red)
  @custom ~r/\A#[0-9a-f]{6}\z/
  @workspace ~r/\Aws:[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/

  @doc "The built-in colors."
  def names, do: @names

  @spec valid?(term()) :: boolean()
  def valid?(color) when color in @names, do: true

  def valid?(color) when is_binary(color),
    do: Regex.match?(@custom, color) or Regex.match?(@workspace, color)

  def valid?(_color), do: false

  @doc "Checks a changeset's color field, and stores it in lowercase."
  def validate_color(changeset, field) do
    changeset
    |> update_change(field, &(&1 && String.downcase(&1)))
    |> validate_change(field, fn _field, color ->
      if valid?(color),
        do: [],
        else: [{field, "must be a color's name, #rrggbb or a workspace color"}]
    end)
  end
end
