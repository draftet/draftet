defmodule Backend.Blocks.BlockTest do
  use ExUnit.Case, async: true

  alias Backend.Blocks.Block

  describe "changeset/2 properties" do
    test "normalizes defaults for each typed property object" do
      assert_properties(:text, %{}, %{})
      assert_properties(:heading_1, %{}, %{})
      assert_properties(:bullet_list, %{}, %{})
      assert_properties(:numbered_list, %{}, %{})
      assert_properties(:quote, %{}, %{})
      assert_properties(:divider, %{}, %{})
      assert_properties(:todo, %{}, %{"checked" => false})
      assert_properties(:code, %{}, %{"language" => "plaintext"})
      assert_properties(:callout, %{}, %{"icon" => "info", "color" => "gray"})
      assert_properties(:page, %{}, %{"icon" => nil, "cover" => nil, "fullWidth" => false})

      assert_properties(:image, %{}, %{
        "fileAssetId" => nil,
        "caption" => "",
        "altText" => "",
        "width" => nil
      })
    end

    test "rejects unknown properties for empty property block types" do
      changeset = changeset(:text, %{"checked" => false})

      refute changeset.valid?
      assert {"invalid", _details} = changeset.errors[:properties]
    end

    test "rejects invalid typed properties" do
      changeset = changeset(:todo, %{"checked" => "not-a-bool"})

      refute changeset.valid?
      assert {"invalid", _details} = changeset.errors[:properties]
    end

    test "rejects unknown typed property keys" do
      changeset = changeset(:code, %{"language" => "elixir", "checked" => true})

      refute changeset.valid?
      assert {"invalid", _details} = changeset.errors[:properties]
    end

    test "validates image asset ids and captions" do
      asset_id = Ecto.UUID.generate()

      assert_properties(
        :image,
        %{"fileAssetId" => asset_id, "caption" => "Diagram", "altText" => "System diagram"},
        %{
          "fileAssetId" => asset_id,
          "caption" => "Diagram",
          "altText" => "System diagram",
          "width" => nil
        }
      )

      refute changeset(:image, %{"fileAssetId" => "not-an-id"}).valid?
      refute changeset(:image, %{"caption" => String.duplicate("x", 2_001)}).valid?
      refute changeset(:image, %{"altText" => String.duplicate("x", 2_001)}).valid?
    end

    test "resets properties to target defaults when type changes without explicit properties" do
      block = %Block{
        type: :todo,
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        alive: true,
        properties: %{"checked" => true},
        text: "Task"
      }

      changeset = Block.changeset(block, %{type: :code})

      assert changeset.valid?
      assert Ecto.Changeset.get_change(changeset, :properties) == %{"language" => "plaintext"}
    end

    test "keeps the text when converting type and never casts text fields" do
      block = %Block{
        type: :text,
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        alive: true,
        properties: %{},
        text: "Existing title"
      }

      changeset =
        Block.changeset(block, %{type: :page, text: "Injected", text_state: "x", text_spans: []})

      assert changeset.valid?
      assert Ecto.Changeset.apply_changes(changeset).text == "Existing title"
      refute Map.has_key?(changeset.changes, :text_state)
      refute Map.has_key?(changeset.changes, :text_spans)
    end
  end

  defp assert_properties(type, properties, expected) do
    changeset = changeset(type, properties)

    assert changeset.valid?
    assert Ecto.Changeset.apply_changes(changeset).properties == expected
  end

  defp changeset(type, properties) do
    Block.changeset(%Block{}, %{
      workspace_id: Ecto.UUID.generate(),
      space_id: Ecto.UUID.generate(),
      type: type,
      alive: true,
      properties: properties
    })
  end
end
