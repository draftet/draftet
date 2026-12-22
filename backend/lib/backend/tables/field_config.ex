defmodule Backend.Tables.FieldConfig do
  import Ecto.Changeset

  alias Backend.Tables.FieldConfig.{
    Datetime,
    Empty,
    File,
    Number,
    Person,
    Relation,
    Rollup,
    Status,
    UniqueId
  }

  @empty_types ~w(title text boolean select multi_select created_time created_by last_edited_time)a

  def normalize(type, attrs) when type in @empty_types, do: normalize_with(Empty, attrs)
  def normalize(:number, attrs), do: normalize_with(Number, attrs)
  def normalize(:datetime, attrs), do: normalize_with(Datetime, attrs)
  def normalize(:status, attrs), do: normalize_with(Status, attrs)
  def normalize(:person, attrs), do: normalize_with(Person, attrs)
  def normalize(:file, attrs), do: normalize_with(File, attrs)
  def normalize(:unique_id, attrs), do: normalize_with(UniqueId, attrs)
  def normalize(:relation, attrs), do: normalize_with(Relation, attrs)
  def normalize(:rollup, attrs), do: normalize_with(Rollup, attrs)

  defp normalize_with(module, attrs) when is_map(attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
    changeset = module.changeset(struct(module), attrs)

    if changeset.valid? do
      {:ok, changeset |> apply_changes() |> to_wire_map()}
    else
      {:error, changeset}
    end
  end

  defp normalize_with(module, _attrs) do
    changeset = module.changeset(struct(module), %{})
    {:error, add_error(changeset, :config, "must be an object")}
  end

  defp to_wire_map(config) do
    config
    |> Map.from_struct()
    |> Map.delete(:__meta__)
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end

  def reject_unknown_keys(changeset, attrs, allowed) do
    case Map.keys(attrs) -- allowed do
      [] -> changeset
      unknown -> add_error(changeset, :config, "unknown keys: #{Enum.join(unknown, ", ")}")
    end
  end
end

defmodule Backend.Tables.FieldConfig.Person do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :cardinality, :string, default: "many"
  end

  def changeset(config, attrs) do
    config
    |> cast(attrs, [:cardinality])
    |> validate_required([:cardinality])
    |> validate_inclusion(:cardinality, ~w(one many))
    |> Backend.Tables.FieldConfig.reject_unknown_keys(attrs, ~w(cardinality))
  end
end

defmodule Backend.Tables.FieldConfig.File do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :cardinality, :string, default: "many"
  end

  def changeset(config, attrs) do
    config
    |> cast(attrs, [:cardinality])
    |> validate_required([:cardinality])
    |> validate_inclusion(:cardinality, ~w(one many))
    |> Backend.Tables.FieldConfig.reject_unknown_keys(attrs, ~w(cardinality))
  end
end

defmodule Backend.Tables.FieldConfig.Status do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :defaultOptionId, :binary_id
  end

  def changeset(config, attrs) do
    config
    |> cast(attrs, [:defaultOptionId])
    |> validate_required([:defaultOptionId])
    |> validate_change(:defaultOptionId, fn :defaultOptionId, value ->
      if Ecto.UUID.cast(value) == :error, do: [defaultOptionId: "must be a UUID"], else: []
    end)
    |> Backend.Tables.FieldConfig.reject_unknown_keys(attrs, ~w(defaultOptionId))
  end
end

defmodule Backend.Tables.FieldConfig.UniqueId do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :prefix, :string, default: ""
  end

  def changeset(config, attrs) do
    config
    |> cast(attrs, [:prefix])
    |> validate_length(:prefix, max: 32)
    |> validate_format(:prefix, ~r/^[[:alnum:]_-]*$/u,
      message: "may contain only letters, numbers, underscores, and hyphens"
    )
    |> Backend.Tables.FieldConfig.reject_unknown_keys(attrs, ~w(prefix))
  end
end

defmodule Backend.Tables.FieldConfig.Empty do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
  end

  def changeset(config, attrs) do
    config
    |> cast(attrs, [])
    |> Backend.Tables.FieldConfig.reject_unknown_keys(attrs, [])
  end
end

defmodule Backend.Tables.FieldConfig.Number do
  use Ecto.Schema
  import Ecto.Changeset

  @formats ~w(number percent currency)

  @primary_key false
  embedded_schema do
    field :format, :string, default: "number"
    # Decimal places shown; without one, numbers show as entered.
    field :precision, :integer
    field :currency, :string
  end

  def changeset(config, attrs) do
    config
    |> cast(attrs, [:format, :precision, :currency])
    |> validate_required([:format])
    |> validate_inclusion(:format, @formats)
    |> validate_number(:precision, greater_than_or_equal_to: 0, less_than_or_equal_to: 18)
    |> validate_length(:currency, is: 3)
    |> validate_currency()
    |> Backend.Tables.FieldConfig.reject_unknown_keys(attrs, ~w(format precision currency))
  end

  defp validate_currency(changeset) do
    format = get_field(changeset, :format)
    currency = get_field(changeset, :currency)

    cond do
      format == "currency" and not (is_binary(currency) and currency =~ ~r/^[A-Z]{3}$/) ->
        add_error(changeset, :currency, "must be an uppercase ISO 4217 code")

      format != "currency" and not is_nil(currency) ->
        add_error(changeset, :currency, "is only allowed for currency format")

      true ->
        changeset
    end
  end
end

defmodule Backend.Tables.FieldConfig.Datetime do
  use Ecto.Schema
  import Ecto.Changeset

  @date_formats ~w(iso us european)

  @primary_key false
  embedded_schema do
    field :dateFormat, :string, default: "iso"
    field :includeTime, :boolean, default: false
    field :timeZone, :string
  end

  def changeset(config, attrs) do
    config
    |> cast(attrs, [:dateFormat, :includeTime, :timeZone])
    |> validate_required([:dateFormat, :includeTime])
    |> validate_inclusion(:dateFormat, @date_formats)
    |> validate_length(:timeZone, min: 1, max: 64)
    |> Backend.Tables.FieldConfig.reject_unknown_keys(
      attrs,
      ~w(dateFormat includeTime timeZone)
    )
  end
end

defmodule Backend.Tables.FieldConfig.Relation do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :targetTableId, :binary_id
    field :cardinality, :string, default: "many"
    field :twoWayFieldId, :binary_id
  end

  def changeset(config, attrs) do
    config
    |> cast(attrs, [:targetTableId, :cardinality, :twoWayFieldId])
    |> validate_required([:cardinality])
    |> validate_inclusion(:cardinality, ~w(one many))
    |> validate_uuid(:targetTableId)
    |> validate_uuid(:twoWayFieldId)
    |> Backend.Tables.FieldConfig.reject_unknown_keys(
      attrs,
      ~w(targetTableId cardinality twoWayFieldId)
    )
  end

  defp validate_uuid(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      case Ecto.UUID.cast(value) do
        {:ok, _uuid} -> []
        :error -> [{field, "must be a UUID"}]
      end
    end)
  end
end

defmodule Backend.Tables.FieldConfig.Rollup do
  use Ecto.Schema
  import Ecto.Changeset

  @aggregations ~w(show_original show_unique count count_values count_unique count_empty count_not_empty percent_empty percent_not_empty sum avg median min max range earliest latest date_range)

  @primary_key false
  embedded_schema do
    field :relationFieldId, :binary_id
    field :targetFieldId, :binary_id
    field :aggregation, :string, default: "count"
    field :format, :string, default: "number"
    # Decimal places shown; without one, numbers show as entered.
    field :precision, :integer
    field :currency, :string
  end

  def changeset(config, attrs) do
    config
    |> cast(attrs, [
      :relationFieldId,
      :targetFieldId,
      :aggregation,
      :format,
      :precision,
      :currency
    ])
    |> validate_required([:aggregation, :format])
    |> validate_inclusion(:aggregation, @aggregations)
    |> validate_inclusion(:format, ~w(number percent currency))
    |> validate_number(:precision, greater_than_or_equal_to: 0, less_than_or_equal_to: 18)
    |> validate_length(:currency, is: 3)
    |> validate_currency()
    |> validate_uuid(:relationFieldId)
    |> validate_uuid(:targetFieldId)
    |> Backend.Tables.FieldConfig.reject_unknown_keys(
      attrs,
      ~w(relationFieldId targetFieldId aggregation format precision currency)
    )
  end

  defp validate_currency(changeset) do
    format = get_field(changeset, :format)
    currency = get_field(changeset, :currency)

    cond do
      format == "currency" and not (is_binary(currency) and currency =~ ~r/^[A-Z]{3}$/) ->
        add_error(changeset, :currency, "must be an uppercase ISO 4217 code")

      format != "currency" and not is_nil(currency) ->
        add_error(changeset, :currency, "is only allowed for currency format")

      true ->
        changeset
    end
  end

  defp validate_uuid(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      case Ecto.UUID.cast(value) do
        {:ok, _uuid} -> []
        :error -> [{field, "must be a UUID"}]
      end
    end)
  end
end
