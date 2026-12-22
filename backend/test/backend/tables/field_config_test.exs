defmodule Backend.Tables.FieldConfigTest do
  use ExUnit.Case, async: true

  alias Backend.Tables.FieldConfig

  test "normalizes each field type through its embedded schema" do
    for type <- [:title, :text, :boolean, :select] do
      assert {:ok, %{}} = FieldConfig.normalize(type, %{})
    end

    # Without a precision, numbers show as entered.
    assert {:ok, %{"format" => "number"} = number} = FieldConfig.normalize(:number, %{})
    assert number["precision"] == nil

    assert {:ok, %{"dateFormat" => "iso", "includeTime" => false}} =
             FieldConfig.normalize(:datetime, %{})

    assert {:ok, %{"cardinality" => "many"}} = FieldConfig.normalize(:relation, %{})
    assert {:ok, %{"cardinality" => "many"}} = FieldConfig.normalize(:person, %{})
    assert {:ok, %{"aggregation" => "count"}} = FieldConfig.normalize(:rollup, %{})
  end

  test "rejects unknown keys and invalid type-specific values" do
    assert {:error, changeset} = FieldConfig.normalize(:text, %{"anything" => true})
    refute changeset.valid?

    assert {:error, changeset} =
             FieldConfig.normalize(:number, %{
               "format" => "currency",
               "currency" => "usd",
               "precision" => 19
             })

    refute changeset.valid?

    assert {:error, changeset} =
             FieldConfig.normalize(:relation, %{"targetTableId" => "not-a-uuid"})

    refute changeset.valid?

    assert {:error, changeset} = FieldConfig.normalize(:person, %{"cardinality" => "two"})
    refute changeset.valid?
  end

  test "normalizes a valid currency config without accepting unrelated data" do
    assert {:ok, %{"format" => "currency", "currency" => "EUR", "precision" => 2}} =
             FieldConfig.normalize(:number, %{
               "format" => "currency",
               "currency" => "EUR",
               "precision" => 2
             })
  end

  @uuid "6f1c9e0a-1d2b-4c3d-8e4f-5a6b7c8d9e0f"

  # Per type: a full valid config, and configs it must refuse.
  @cases [
    {:title, %{}, [%{"x" => 1}]},
    {:text, %{}, [%{"x" => 1}]},
    {:boolean, %{}, [%{"x" => 1}]},
    {:select, %{}, [%{"options" => []}]},
    {:multi_select, %{}, [%{"options" => []}]},
    {:created_time, %{}, [%{"x" => 1}]},
    {:created_by, %{}, [%{"x" => 1}]},
    {:last_edited_time, %{}, [%{"x" => 1}]},
    {:number, %{"format" => "currency", "precision" => 0, "currency" => "EUR"},
     [
       %{"format" => "fraction"},
       %{"precision" => -1},
       %{"precision" => 19},
       %{"precision" => "two"},
       %{"format" => "currency"},
       %{"format" => "currency", "currency" => "eur"},
       %{"format" => "number", "currency" => "EUR"},
       %{"format" => nil}
     ]},
    {:datetime,
     %{
       "dateFormat" => "us",
       "includeTime" => true,
       "timeZone" => "Europe/Berlin"
     },
     [
       %{"dateFormat" => "unix"},
       %{"includeTime" => "yes"},
       %{"allowRange" => true},
       %{"timeZone" => String.duplicate("a", 65)}
     ]},
    {:status, %{"defaultOptionId" => @uuid},
     [%{}, %{"defaultOptionId" => "todo"}, %{"defaultOptionId" => @uuid, "x" => 1}]},
    {:person, %{"cardinality" => "one"}, [%{"cardinality" => "all"}, %{"cardinality" => 1}]},
    {:unique_id, %{"prefix" => "TASK-1_a"},
     [%{"prefix" => "TASK 1"}, %{"prefix" => String.duplicate("a", 33)}, %{"prefix" => 1}]},
    {:relation, %{"targetTableId" => @uuid, "cardinality" => "one", "twoWayFieldId" => @uuid},
     [
       %{"targetTableId" => "table"},
       %{"twoWayFieldId" => "field"},
       %{"cardinality" => "some"},
       %{"targetTableId" => 1}
     ]},
    {:rollup,
     %{
       "relationFieldId" => @uuid,
       "targetFieldId" => @uuid,
       "aggregation" => "sum",
       "format" => "currency",
       "precision" => 1,
       "currency" => "USD"
     },
     [
       %{"aggregation" => "product"},
       %{"relationFieldId" => "field"},
       %{"targetFieldId" => "field"},
       %{"format" => "currency"},
       %{"format" => "percent", "currency" => "USD"},
       %{"precision" => 30}
     ]}
  ]

  test "every field type keeps a full valid config and refuses invalid ones and other shapes" do
    for {type, valid, invalid} <- @cases do
      assert {:ok, ^valid} = FieldConfig.normalize(type, valid), "#{type}: #{inspect(valid)}"

      for config <- invalid ++ [Map.put(valid, "unknown", true)] do
        assert {:error, %Ecto.Changeset{valid?: false}} = FieldConfig.normalize(type, config),
               "#{type} accepted #{inspect(config)}"
      end

      for shape <- [nil, [], "config", 1] do
        assert {:error, %Ecto.Changeset{valid?: false}} = FieldConfig.normalize(type, shape),
               "#{type} accepted #{inspect(shape)}"
      end
    end
  end
end
