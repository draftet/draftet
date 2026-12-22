defmodule Backend.Blocks.Properties do
  import Ecto.Changeset

  alias Backend.Blocks.Properties.{
    Callout,
    Code,
    DatabaseView,
    Embed,
    Empty,
    App,
    AppEmbed,
    File,
    Html,
    Image,
    Page,
    Table,
    TableView,
    Todo
  }

  @empty_types ~w(database conversation agent text heading_1 heading_2 heading_3 heading_4 bullet_list numbered_list quote divider)a

  def normalize(type, attrs) when type in @empty_types, do: normalize_with(Empty, attrs || %{})
  def normalize(:table, attrs), do: normalize_with(Table, attrs || %{})
  def normalize(:todo, attrs), do: normalize_with(Todo, attrs || %{})
  def normalize(:code, attrs), do: normalize_with(Code, attrs || %{})
  def normalize(:callout, attrs), do: normalize_with(Callout, attrs || %{})
  def normalize(:page, attrs), do: normalize_with(Page, attrs || %{})
  def normalize(:table_view, attrs), do: normalize_with(TableView, attrs || %{})
  def normalize(:database_view, attrs), do: normalize_with(DatabaseView, attrs || %{})
  def normalize(:image, attrs), do: normalize_with(Image, attrs || %{})
  def normalize(:file, attrs), do: normalize_with(File, attrs || %{})
  def normalize(:html, attrs), do: normalize_with(Html, attrs || %{})
  def normalize(:embed, attrs), do: normalize_with(Embed, attrs || %{})
  def normalize(:app, attrs), do: normalize_with(App, attrs || %{})
  def normalize(:app_embed, attrs), do: normalize_with(AppEmbed, attrs || %{})

  def defaults(type) do
    {:ok, defaults} = normalize(type, %{})
    defaults
  end

  defp normalize_with(module, attrs) when is_map(attrs) do
    changeset = module.changeset(struct(module), attrs)

    if changeset.valid? do
      {:ok, changeset |> apply_changes() |> strip_embedded_struct()}
    else
      {:error, changeset}
    end
  end

  defp normalize_with(module, _attrs) do
    module
    |> struct()
    |> module.changeset(%{})
    |> add_error(:properties, "must be an object")
    |> then(&{:error, &1})
  end

  defp strip_embedded_struct(struct) do
    struct
    |> Map.from_struct()
    |> Map.delete(:__meta__)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end
end

defmodule Backend.Blocks.Properties.Empty do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
  end

  def changeset(properties, attrs) do
    properties
    |> cast(attrs, [])
    |> reject_unknown_keys(attrs)
  end

  defp reject_unknown_keys(changeset, attrs) do
    if map_size(attrs) == 0 do
      changeset
    else
      add_error(changeset, :properties, "does not accept properties")
    end
  end
end

defmodule Backend.Blocks.Properties.Todo do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :checked, :boolean, default: false
  end

  def changeset(properties, attrs) do
    properties
    |> cast(attrs, [:checked])
    |> validate_required([:checked])
    |> reject_unknown_keys(attrs, ~w(checked))
  end

  defp reject_unknown_keys(changeset, attrs, allowed) do
    unknown = Map.keys(attrs) -- allowed

    if unknown == [],
      do: changeset,
      else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
  end
end

defmodule Backend.Blocks.Properties.Code do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :language, :string, default: "plaintext"
  end

  def changeset(properties, attrs) do
    properties
    |> cast(attrs, [:language])
    |> validate_required([:language])
    |> validate_length(:language, min: 1, max: 64)
    |> reject_unknown_keys(attrs, ~w(language))
  end

  defp reject_unknown_keys(changeset, attrs, allowed) do
    unknown = Map.keys(attrs) -- allowed

    if unknown == [],
      do: changeset,
      else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
  end
end

defmodule Backend.Blocks.Properties.Callout do
  use Ecto.Schema
  import Ecto.Changeset

  @colors ~w(gray brown orange yellow green blue purple pink red)

  @primary_key false
  embedded_schema do
    field :icon, :string, default: "info"
    field :color, :string, default: "gray"
  end

  def changeset(properties, attrs) do
    properties
    |> cast(attrs, [:icon, :color])
    |> validate_required([:icon, :color])
    |> validate_length(:icon, min: 1, max: 64)
    |> validate_inclusion(:color, @colors)
    |> reject_unknown_keys(attrs, ~w(icon color))
  end

  defp reject_unknown_keys(changeset, attrs, allowed) do
    unknown = Map.keys(attrs) -- allowed

    if unknown == [],
      do: changeset,
      else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
  end
end

defmodule Backend.Blocks.Properties.Page do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :icon, :string
    field :cover, :string
    field :fullWidth, :boolean, default: false
  end

  def changeset(properties, attrs) do
    properties
    |> cast(attrs, [:icon, :cover, :fullWidth])
    |> validate_length(:icon, max: 128)
    |> validate_length(:cover, max: 2048)
    |> reject_unknown_keys(attrs, ~w(icon cover fullWidth))
  end

  defp reject_unknown_keys(changeset, attrs, allowed) do
    unknown = Map.keys(attrs) -- allowed

    if unknown == [],
      do: changeset,
      else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
  end
end

defmodule Backend.Blocks.Properties.Table do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :pagesEnabled, :boolean, default: true
  end

  def changeset(properties, attrs) do
    properties
    |> cast(attrs, [:pagesEnabled])
    |> validate_required([:pagesEnabled])
    |> reject_unknown_keys(attrs, ~w(pagesEnabled))
  end

  defp reject_unknown_keys(changeset, attrs, allowed) do
    unknown = Map.keys(attrs) -- allowed

    if unknown == [],
      do: changeset,
      else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
  end
end

defmodule Backend.Blocks.Properties.TableView do
  use Ecto.Schema
  import Ecto.Changeset

  @view_types ~w(grid board list calendar gallery timeline html)
  @card_sizes ~w(small medium large)
  @calendar_ranges ~w(month week)
  @timeline_scales ~w(week month quarter)
  @max_html_bytes 2_097_152

  @primary_key false
  embedded_schema do
    field :tableBlockId, :binary_id
    field :viewType, :string, default: "grid"
    field :fieldOrder, {:array, :binary_id}, default: []
    field :fieldVisibility, :map, default: %{}
    # Locked: every reader sees only its rows. Default: where readers start, and may remove.
    field :filter, :map, default: %{}
    field :defaultFilter, :map, default: %{}
    field :sort, {:array, :map}, default: []
    # Readers can't change the order.
    field :sortLocked, :boolean, default: false
    # Custom sandboxed HTML/JS rendered when `viewType == "html"`.
    field :html, :string, default: ""
    # Board grouping field (`status` / `select` / `person` / `boolean`).
    field :groupByFieldId, :binary_id
    field :hideEmptyGroups, :boolean, default: false
    field :groupOrder, {:array, :string}, default: []
    # Calendar & Timeline date fields (`datetime` or `created_time`).
    field :dateFieldId, :binary_id
    field :endDateFieldId, :binary_id
    field :calendarRange, :string, default: "month"
    field :timelineScale, :string, default: "month"
    field :timelineShowTable, :boolean, default: true
    # Gallery card size (`small` / `medium` / `large`).
    field :cardSize, :string, default: "medium"
    # Grid presentation: custom column widths (`%{field_id => px}`), text wrapping, and frozen columns.
    field :columnWidths, :map, default: %{}
    field :wrapCells, :boolean, default: false
    field :frozenColumns, :integer, default: 0
  end

  def changeset(properties, attrs) do
    properties
    |> cast(attrs, [
      :tableBlockId,
      :viewType,
      :fieldOrder,
      :fieldVisibility,
      :filter,
      :defaultFilter,
      :sort,
      :sortLocked,
      :groupByFieldId,
      :hideEmptyGroups,
      :groupOrder,
      :dateFieldId,
      :endDateFieldId,
      :calendarRange,
      :timelineScale,
      :timelineShowTable,
      :cardSize,
      :columnWidths,
      :wrapCells,
      :frozenColumns
    ])
    |> cast(attrs, [:html], empty_values: [])
    |> validate_inclusion(:viewType, @view_types)
    |> validate_inclusion(:cardSize, @card_sizes)
    |> validate_inclusion(:calendarRange, @calendar_ranges)
    |> validate_inclusion(:timelineScale, @timeline_scales)
    |> validate_number(:frozenColumns, greater_than_or_equal_to: 0, less_than_or_equal_to: 5)
    |> validate_html_size()
    |> validate_field_order()
    |> validate_group_order()
    |> validate_field_visibility()
    |> validate_column_widths()
    |> validate_filter(:filter)
    |> validate_filter(:defaultFilter)
    |> validate_sort()
    |> reject_unknown_keys(
      attrs,
      ~w(tableBlockId viewType fieldOrder fieldVisibility filter defaultFilter sort sortLocked html groupByFieldId hideEmptyGroups groupOrder dateFieldId endDateFieldId calendarRange timelineScale timelineShowTable cardSize columnWidths wrapCells frozenColumns)
    )
  end

  defp validate_html_size(changeset) do
    validate_change(changeset, :html, fn :html, html ->
      if is_binary(html) and byte_size(html) <= @max_html_bytes,
        do: [],
        else: [html: "must be at most #{@max_html_bytes} bytes"]
    end)
  end

  defp validate_field_order(changeset) do
    validate_change(changeset, :fieldOrder, fn :fieldOrder, field_order ->
      if length(field_order) == length(Enum.uniq(field_order)),
        do: [],
        else: [fieldOrder: "must not contain duplicate field IDs"]
    end)
  end

  defp validate_group_order(changeset) do
    validate_change(changeset, :groupOrder, fn :groupOrder, group_order ->
      cond do
        length(group_order) != length(Enum.uniq(group_order)) ->
          [groupOrder: "must not contain duplicate group keys"]

        Enum.any?(group_order, &(not is_binary(&1) or byte_size(&1) == 0)) ->
          [groupOrder: "must contain non-empty strings"]

        true ->
          []
      end
    end)
  end

  defp validate_filter(changeset, key) do
    validate_change(changeset, key, fn ^key, filter ->
      case filter_shape(filter, 1) do
        {:ok, count} when count <= 20 -> []
        {:ok, _count} -> [{key, "must contain at most 20 conditions"}]
        {:error, message} -> [{key, message}]
      end
    end)
  end

  defp filter_shape(filter, _depth) when filter == %{}, do: {:ok, 0}

  defp filter_shape(%{"operator" => operator, "conditions" => conditions} = filter, depth)
       when operator in ["and", "or"] and is_list(conditions) do
    cond do
      Map.keys(filter) |> Enum.sort() != ["conditions", "operator"] ->
        {:error, "group contains unknown keys"}

      depth > 3 ->
        {:error, "nesting may not exceed 3 levels"}

      conditions == [] ->
        {:error, "groups must not be empty"}

      true ->
        Enum.reduce_while(conditions, {:ok, 0}, fn condition, {:ok, count} ->
          case filter_shape(condition, depth + 1) do
            {:ok, child_count} -> {:cont, {:ok, count + child_count}}
            error -> {:halt, error}
          end
        end)
    end
  end

  defp filter_shape(%{"fieldId" => field_id, "operator" => operator} = filter, _depth) do
    allowed_keys = ["fieldId", "operator", "value"]

    cond do
      Map.keys(filter) -- allowed_keys != [] -> {:error, "condition contains unknown keys"}
      not match?({:ok, _}, Ecto.UUID.cast(field_id)) -> {:error, "fieldId must be a UUID"}
      not is_binary(operator) or operator == "" -> {:error, "operator must be a string"}
      true -> {:ok, 1}
    end
  end

  defp filter_shape(_filter, _depth), do: {:error, "has an invalid query shape"}

  defp validate_sort(changeset) do
    validate_change(changeset, :sort, fn :sort, sort ->
      cond do
        length(sort) > 3 ->
          [sort: "must contain at most 3 fields"]

        true ->
          ids = Enum.map(sort, &Map.get(&1, "fieldId"))

          cond do
            Enum.any?(sort, &(not valid_sort_entry?(&1))) ->
              [sort: "entries must contain a field UUID, direction, and null ordering"]

            length(ids) != length(Enum.uniq(ids)) ->
              [sort: "field IDs must be unique"]

            true ->
              []
          end
      end
    end)
  end

  defp valid_sort_entry?(entry) when is_map(entry) do
    Map.keys(entry) -- ["fieldId", "direction", "nulls"] == [] and
      match?({:ok, _}, Ecto.UUID.cast(Map.get(entry, "fieldId"))) and
      Map.get(entry, "direction", "asc") in ["asc", "desc"] and
      Map.get(entry, "nulls", "last") in ["first", "last"]
  end

  defp valid_sort_entry?(_entry), do: false

  defp reject_unknown_keys(changeset, attrs, allowed) do
    unknown = Map.keys(attrs) -- allowed

    if unknown == [],
      do: changeset,
      else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
  end

  defp validate_field_visibility(changeset) do
    validate_change(changeset, :fieldVisibility, fn :fieldVisibility, visibility ->
      Enum.flat_map(visibility, fn {field_id, visible} ->
        cond do
          not match?({:ok, _}, Ecto.UUID.cast(field_id)) ->
            [fieldVisibility: "keys must be field UUIDs"]

          not is_boolean(visible) ->
            [fieldVisibility: "values must be booleans"]

          true ->
            []
        end
      end)
    end)
  end

  defp validate_column_widths(changeset) do
    validate_change(changeset, :columnWidths, fn :columnWidths, widths ->
      Enum.flat_map(widths, fn {field_id, width} ->
        cond do
          not match?({:ok, _}, Ecto.UUID.cast(field_id)) ->
            [columnWidths: "keys must be field UUIDs"]

          not (is_integer(width) and width >= 80 and width <= 800) ->
            [columnWidths: "values must be integers between 80 and 800"]

          true ->
            []
        end
      end)
    end)
  end
end

defmodule Backend.Blocks.Properties.DatabaseView do
  @moduledoc "A block that shows one view of a database; the view decides what it shows."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :viewId, :binary_id
  end

  def changeset(properties, attrs) do
    unknown = Map.keys(attrs) -- ["viewId"]

    properties
    |> cast(attrs, [:viewId])
    |> then(fn changeset ->
      if unknown == [],
        do: changeset,
        else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
    end)
  end
end

defmodule Backend.Blocks.Properties.Html do
  @moduledoc """
  A block of HTML, shown in a sandbox (the web app's `HtmlBlock`). It reads no data: an app does
  (`Backend.Blocks.Properties.App`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :html, :string, default: ""
    field :height, :integer
  end

  def changeset(properties, attrs) do
    unknown = Map.keys(attrs) -- ["html", "height"]

    properties
    |> cast(attrs, [:html], empty_values: [])
    |> cast(attrs, [:height])
    |> validate_length(:html, max: 200_000)
    |> validate_number(:height, greater_than_or_equal_to: 80, less_than_or_equal_to: 2400)
    |> then(fn changeset ->
      if unknown == [],
        do: changeset,
        else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
    end)
  end
end

defmodule Backend.Blocks.Properties.App do
  @moduledoc """
  An app's page (`Backend.Apps`):
    * `uiHashes` — named HTML UI bundle SHA-256 hashes (`%{entry => sha256}`), stored in `Backend.Apps.Blobs`;
    * `functionsHash` — SHA-256 hash of the bundled ES module (`Backend.Functions`), stored in `Backend.Apps.Blobs`;
    * `tables` — bound workspace or app-owned tables (`[%{"alias" => ..., "tableId" => ...}]`);
    * `icon` — optional page/emoji/file icon.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @max_tables 50
  @max_ui_entries 20
  @alias_re ~r/^[a-zA-Z_][a-zA-Z0-9_-]{0,63}$/
  @entry_re ~r/^[a-zA-Z0-9_-]{1,64}$/

  @primary_key false
  embedded_schema do
    field :uiHashes, :map, default: %{}
    field :functionsHash, :string
    field :tables, {:array, :map}, default: []
    field :icon, :string
  end

  def changeset(properties, attrs) do
    unknown = Map.keys(attrs) -- ["uiHashes", "functionsHash", "tables", "icon"]

    properties
    |> cast(attrs, [:uiHashes, :tables], empty_values: [])
    |> cast(attrs, [:functionsHash, :icon])
    |> validate_length(:icon, max: 128)
    |> validate_change(:functionsHash, fn :functionsHash, hash ->
      if is_nil(hash) or Backend.Apps.Blobs.valid_hash?(hash),
        do: [],
        else: [functionsHash: "must be a 64-character sha256 hex digest"]
    end)
    |> validate_change(:uiHashes, fn :uiHashes, ui_hashes -> validate_ui_hashes(ui_hashes) end)
    |> validate_length(:tables, max: @max_tables)
    |> update_change(:tables, fn tables -> Enum.map(tables, &normalize_table/1) end)
    |> validate_change(:tables, fn :tables, tables ->
      cond do
        Enum.any?(tables, &(&1 == :invalid)) ->
          [tables: "are {alias, tableId}: a valid identifier alias and table id"]

        length(Enum.uniq_by(tables, & &1["alias"])) != length(tables) ->
          [tables: "must have unique aliases"]

        length(Enum.uniq_by(tables, & &1["tableId"])) != length(tables) ->
          [tables: "list each table at most once"]

        true ->
          []
      end
    end)
    |> then(fn changeset ->
      if unknown == [],
        do: changeset,
        else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
    end)
  end

  defp validate_ui_hashes(ui_hashes) when is_map(ui_hashes) do
    cond do
      map_size(ui_hashes) > @max_ui_entries ->
        [uiHashes: "at most #{@max_ui_entries} UI entries are allowed"]

      Enum.any?(ui_hashes, fn {entry, hash} ->
        not (is_binary(entry) and Regex.match?(@entry_re, entry) and
               Backend.Apps.Blobs.valid_hash?(hash))
      end) ->
        [uiHashes: "entries must map valid names to sha256 hashes"]

      true ->
        []
    end
  end

  defp validate_ui_hashes(_), do: [uiHashes: "must be an object mapping entry names to hashes"]

  defp normalize_table(%{"alias" => alias_name, "tableId" => id} = entry)
       when is_binary(alias_name) and is_binary(id) do
    trimmed = String.trim(alias_name)

    with true <- Regex.match?(@alias_re, trimmed),
         {:ok, id} <- Ecto.UUID.cast(id),
         [] <- Map.keys(entry) -- ["alias", "tableId"] do
      %{"alias" => trimmed, "tableId" => id}
    else
      _ -> :invalid
    end
  end

  defp normalize_table(_entry), do: :invalid
end

defmodule Backend.Blocks.Properties.AppEmbed do
  @moduledoc "A block that shows an app (`appId`, optional `entry` and `props`) on another page."
  use Ecto.Schema
  import Ecto.Changeset

  @entry_re ~r/^[a-zA-Z0-9_-]{1,64}$/

  @primary_key false
  embedded_schema do
    field :appId, :binary_id
    field :entry, :string, default: "main"
    field :props, :map, default: %{}
    field :height, :integer
  end

  def changeset(properties, attrs) do
    unknown = Map.keys(attrs) -- ["appId", "entry", "props", "height"]

    properties
    |> cast(attrs, [:appId, :entry, :props], empty_values: [])
    |> cast(attrs, [:height])
    |> validate_format(:entry, @entry_re)
    |> validate_number(:height, greater_than_or_equal_to: 80, less_than_or_equal_to: 2400)
    |> then(fn changeset ->
      if unknown == [],
        do: changeset,
        else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
    end)
  end
end

defmodule Backend.Blocks.Properties.Embed do
  @moduledoc "An external `https://` URL embedded in a page (`<iframe src=...>`)."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :url, :string, default: ""
    # `nil` lets video embeds use a responsive 16:9 aspect ratio and other embeds use a default height.
    field :height, :integer
    # Percentage of the page column (`25..250`); `nil` fills 100%, `> 100` breaks out wider than the text column.
    field :width, :integer
    field :caption, :string, default: ""
  end

  def changeset(properties, attrs) do
    unknown = Map.keys(attrs) -- ["url", "height", "width", "caption"]

    properties
    |> cast(attrs, [:url, :caption], empty_values: [])
    |> cast(attrs, [:height, :width])
    |> validate_number(:height, greater_than_or_equal_to: 120, less_than_or_equal_to: 2000)
    |> validate_number(:width, greater_than_or_equal_to: 25, less_than_or_equal_to: 250)
    |> validate_length(:url, max: 2048)
    |> validate_length(:caption, max: 500)
    |> validate_url()
    |> then(fn changeset ->
      if unknown == [],
        do: changeset,
        else: add_error(changeset, :properties, "unknown keys: #{Enum.join(unknown, ", ")}")
    end)
  end

  defp validate_url(changeset) do
    validate_change(changeset, :url, fn :url, url ->
      trimmed = String.trim(url)

      cond do
        trimmed == "" ->
          []

        true ->
          case URI.parse(trimmed) do
            %URI{scheme: "https", host: host, userinfo: nil}
            when is_binary(host) and host != "" ->
              []

            _ ->
              [url: "must be a valid https:// URL without credentials"]
          end
      end
    end)
  end
end
