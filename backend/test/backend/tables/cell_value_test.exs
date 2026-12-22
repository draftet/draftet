defmodule Backend.Tables.CellValueTest do
  use ExUnit.Case, async: true

  alias Backend.Tables.CellValue

  test "enforces text and decimal storage limits before PostgreSQL" do
    assert {:ok, _value} = CellValue.normalize(:text, String.duplicate("x", 100_000))
    assert {:error, _message} = CellValue.normalize(:text, String.duplicate("x", 100_001))

    assert {:ok, %Decimal{}} =
             CellValue.normalize(:number, "99999999999999999999.123456789012345678")

    assert {:error, _message} =
             CellValue.normalize(:number, "100000000000000000000.123456789012345678")

    assert {:error, _message} = CellValue.normalize(:number, "1.1234567890123456789")
  end

  test "normalizes datetime values as integer Unix epoch milliseconds" do
    ms = DateTime.to_unix(~U[2026-08-24 10:00:00.000Z], :millisecond)
    assert {:ok, ^ms} = CellValue.normalize(:datetime, ms)
    assert {:ok, 0} = CellValue.normalize(:datetime, 0)
    assert {:ok, nil} = CellValue.normalize(:datetime, nil)
    assert CellValue.to_wire(:datetime, ms) == ms

    assert {:error, _message} = CellValue.normalize(:datetime, "2026-08-24")
    assert {:error, _message} = CellValue.normalize(:datetime, %{"start" => "2026-08-24"})
    assert {:error, _message} = CellValue.normalize(:datetime, CellValue.max_epoch_ms() + 1)
    assert {:error, _message} = CellValue.normalize(:datetime, CellValue.min_epoch_ms() - 1)
  end

  test "requires unique UUID multi-select values" do
    id = Ecto.UUID.generate()
    assert {:ok, [^id]} = CellValue.normalize(:multi_select, [id])
    assert {:error, _message} = CellValue.normalize(:multi_select, [id, id])
    assert {:error, _message} = CellValue.normalize(:status, "not-a-uuid")
    assert {:error, "status value must be an option UUID"} = CellValue.normalize(:status, nil)
  end

  test "requires unique UUID relation values within the fan-out limit" do
    id = Ecto.UUID.generate()
    assert {:ok, [^id]} = CellValue.normalize(:relation, [id])
    assert {:error, _message} = CellValue.normalize(:relation, [id, id])

    too_many = for _index <- 1..1_001, do: Ecto.UUID.generate()
    assert {:error, _message} = CellValue.normalize(:relation, too_many)
  end

  test "requires person values to be unique user UUIDs" do
    id = Ecto.UUID.generate()
    assert {:ok, [^id]} = CellValue.normalize(:person, [id])
    assert {:ok, nil} = CellValue.normalize(:person, nil)
    assert {:error, _message} = CellValue.normalize(:person, [id, id])
    assert {:error, _message} = CellValue.normalize(:person, ["not-a-uuid"])
  end
end
