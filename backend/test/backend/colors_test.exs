defmodule Backend.ColorsTest do
  use ExUnit.Case, async: true

  alias Backend.Blocks.Properties.Callout
  alias Backend.Colors
  alias Backend.Tables.FieldOption

  @workspace_color "ws:0190f3c2-6b1e-7c44-9a53-2f1d0c5b7e88"

  test "names, custom colors and workspace colors are valid" do
    for color <- Colors.names() ++ ["#e11d48", @workspace_color], do: assert(Colors.valid?(color))

    for color <- [
          "neon",
          "",
          nil,
          7,
          "#e11d4",
          "#E11D48",
          "#e11d48\n",
          "#e11d48;",
          "ws:brand",
          @workspace_color <> "\n"
        ],
        do: refute(Colors.valid?(color), inspect(color))
  end

  test "options and callouts take them, in lowercase" do
    for {color, stored} <- [
          {"blue", "blue"},
          {"#E11D48", "#e11d48"},
          {@workspace_color, @workspace_color}
        ] do
      option = FieldOption.changeset(%FieldOption{}, %{color: color})
      assert Ecto.Changeset.get_field(option, :color) == stored
      refute option.errors[:color]

      callout = Callout.changeset(%Callout{}, %{"color" => color})
      assert callout.valid?
      assert Ecto.Changeset.get_field(callout, :color) == stored
    end

    assert FieldOption.changeset(%FieldOption{}, %{color: "neon"}).errors[:color]
    refute Callout.changeset(%Callout{}, %{"color" => "red;"}).valid?
  end

  test "a callout's icon has room for a workspace color" do
    icon = "icon:arrow-left-right-circle:" <> @workspace_color
    assert Callout.changeset(%Callout{}, %{"icon" => icon}).valid?
  end
end
