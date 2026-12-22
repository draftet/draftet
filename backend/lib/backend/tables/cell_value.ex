defmodule Backend.Tables.CellValue do
  @max_text_length 100_000
  @max_number_input_length 128
  @max_number_precision 38
  @max_number_scale 18
  @max_number_integer_digits 20
  @max_relation_values 1_000
  # Year 0001-01-01T00:00:00.000Z .. 9999-12-31T23:59:59.999Z in Unix epoch milliseconds.
  @min_epoch_ms -62_135_596_800_000
  @max_epoch_ms 253_402_300_799_999

  def max_text_length, do: @max_text_length
  def max_number_precision, do: @max_number_precision
  def max_number_scale, do: @max_number_scale
  def min_epoch_ms, do: @min_epoch_ms
  def max_epoch_ms, do: @max_epoch_ms

  def normalize(type, value, config) do
    with {:ok, normalized} <- normalize(type, value),
         :ok <- validate_for_config(type, normalized, config) do
      {:ok, normalized}
    end
  end

  def normalize(type, nil)
      when type in [:title, :text, :number, :datetime, :select, :multi_select],
      do: {:ok, nil}

  def normalize(type, value) when type in [:title, :text] and is_binary(value) do
    if String.length(value) <= @max_text_length,
      do: {:ok, value},
      else: {:error, "#{type} exceeds #{@max_text_length} characters"}
  end

  def normalize(type, _value) when type in [:title, :text],
    do: {:error, "#{type} value must be a string or null"}

  def normalize(:number, value) when is_binary(value) do
    with true <- byte_size(value) <= @max_number_input_length,
         true <- Regex.match?(~r/^[+-]?\d+(?:\.\d+)?$/, value),
         decimal <- decimal_from_string(value),
         true <- valid_decimal?(decimal) do
      {:ok, decimal}
    else
      _ ->
        {:error,
         "number must be a decimal string with at most #{@max_number_integer_digits} integer digits and #{@max_number_scale} decimal places"}
    end
  end

  def normalize(:number, _value), do: {:error, "number value must be a decimal string or null"}

  def normalize(:boolean, value) when is_boolean(value), do: {:ok, value}
  def normalize(:boolean, _value), do: {:error, "boolean value must be true or false"}

  def normalize(:datetime, value)
      when is_integer(value) and value >= @min_epoch_ms and value <= @max_epoch_ms,
      do: {:ok, value}

  def normalize(:datetime, _value),
    do: {:error, "datetime value must be a Unix epoch millisecond integer or null"}

  def normalize(:select, value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "select value must be an option UUID or null"}
    end
  end

  def normalize(:select, _value), do: {:error, "select value must be an option UUID or null"}

  def normalize(:status, value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "status value must be an option UUID"}
    end
  end

  def normalize(:status, _value), do: {:error, "status value must be an option UUID"}

  def normalize(:multi_select, values) when is_list(values) do
    with true <- length(values) <= @max_relation_values,
         true <- length(Enum.uniq(values)) == length(values),
         {:ok, uuids} <- cast_uuids(values) do
      {:ok, uuids}
    else
      _ ->
        {:error,
         "multi-select value must contain at most #{@max_relation_values} unique option UUIDs"}
    end
  end

  def normalize(:multi_select, _value),
    do: {:error, "multi-select value must be an array of option UUIDs or null"}

  def normalize(:person, nil), do: {:ok, nil}

  def normalize(:person, values) when is_list(values) do
    with true <- length(values) <= @max_relation_values,
         true <- length(Enum.uniq(values)) == length(values),
         {:ok, uuids} <- cast_uuids(values) do
      {:ok, uuids}
    else
      _ ->
        {:error, "person value must contain at most #{@max_relation_values} unique user UUIDs"}
    end
  end

  def normalize(:person, _value),
    do: {:error, "person value must be an array of user UUIDs or null"}

  def normalize(:file, nil), do: {:ok, nil}

  def normalize(:file, values) when is_list(values) do
    with true <- length(values) <= @max_relation_values,
         true <- length(Enum.uniq(values)) == length(values),
         {:ok, uuids} <- cast_uuids(values) do
      {:ok, uuids}
    else
      _ ->
        {:error, "file value must contain at most #{@max_relation_values} unique file UUIDs"}
    end
  end

  def normalize(:file, _value),
    do: {:error, "file value must be an array of file UUIDs or null"}

  def normalize(:relation, nil), do: {:ok, nil}

  def normalize(:relation, values) when is_list(values) do
    with true <- length(values) <= @max_relation_values,
         true <- length(Enum.uniq(values)) == length(values),
         {:ok, uuids} <- cast_uuids(values) do
      {:ok, uuids}
    else
      _ ->
        {:error, "relation value must contain at most #{@max_relation_values} unique row UUIDs"}
    end
  end

  def normalize(:relation, _value),
    do: {:error, "relation value must be an array of row UUIDs or null"}

  def normalize(type, _value), do: {:error, "field type #{type} is not directly editable"}

  def to_wire(:number, %Decimal{} = value),
    do: value |> Decimal.normalize() |> Decimal.to_string(:normal)

  def to_wire(:datetime, value) when is_integer(value), do: value
  def to_wire(:datetime, %DateTime{} = value), do: DateTime.to_iso8601(value)
  def to_wire(_type, value), do: value

  defp valid_decimal?(%Decimal{coef: coefficient, exp: exponent}) when is_integer(coefficient) do
    coefficient_digits = coefficient |> abs() |> Integer.digits() |> length()
    scale = max(-exponent, 0)
    integer_digits = max(coefficient_digits + exponent, 0)

    integer_digits <= @max_number_integer_digits and coefficient_digits <= @max_number_precision and
      scale <= @max_number_scale
  end

  defp decimal_from_string(value) do
    {sign, unsigned} =
      case value do
        "-" <> rest -> {-1, rest}
        "+" <> rest -> {1, rest}
        rest -> {1, rest}
      end

    [integer, fraction] =
      case String.split(unsigned, ".", parts: 2) do
        [integer] -> [integer, ""]
        parts -> parts
      end

    %Decimal{
      sign: sign,
      coef: String.to_integer(integer <> fraction),
      exp: -String.length(fraction)
    }
  end

  defp cast_uuids(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, result} ->
      case Ecto.UUID.cast(value) do
        {:ok, uuid} -> {:cont, {:ok, [uuid | result]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, result} -> {:ok, Enum.reverse(result)}
      :error -> :error
    end
  end

  defp validate_for_config(_type, _value, _config), do: :ok
end
