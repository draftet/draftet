defmodule Backend.Tables.Field do
  use Ecto.Schema
  import Ecto.Changeset

  alias Backend.Tables.FieldConfig

  @types ~w(title text number boolean datetime select multi_select status person file created_time created_by last_edited_time unique_id relation rollup)a

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "table_fields" do
    field :name, :string
    field :type, Ecto.Enum, values: @types
    field :config, :map, default: %{}
    field :rank, :string
    field :alive, :boolean, default: true
    field :deleted_at, :utc_datetime_usec
    field :config_version, :integer, default: 1
    # Set by the database when the field is created; devices key values by it.
    field :number, :integer, read_after_writes: true

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :table, Backend.Blocks.Block
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by
    belongs_to :updater, Backend.Accounts.WorkspaceUser, foreign_key: :updated_by
    belongs_to :deleter, Backend.Accounts.WorkspaceUser, foreign_key: :deleted_by

    has_many :options, Backend.Tables.FieldOption

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(field, attrs) do
    field
    |> cast(attrs, [
      :id,
      :workspace_id,
      :table_id,
      :name,
      :type,
      :config,
      :rank,
      :alive,
      :deleted_at,
      :deleted_by,
      :config_version,
      :created_by,
      :updated_by
    ])
    |> validate_required([
      :workspace_id,
      :table_id,
      :name,
      :type,
      :config,
      :rank,
      :alive,
      :config_version
    ])
    |> validate_number(:config_version, greater_than: 0)
    |> validate_length(:name, min: 1, max: 255)
    |> validate_length(:rank, min: 1, max: 255)
    |> unique_constraint(:type, name: :table_fields_one_live_unique_id_idx)
    |> unique_constraint(:type, name: :table_fields_one_live_created_time_idx)
    |> unique_constraint(:type, name: :table_fields_one_live_created_by_idx)
    |> unique_constraint(:type, name: :table_fields_one_live_last_edited_time_idx)
    |> validate_and_normalize_config()
  end

  defp validate_and_normalize_config(changeset) do
    with type when not is_nil(type) <- get_field(changeset, :type),
         config when is_map(config) <- get_field(changeset, :config),
         {:ok, normalized} <- FieldConfig.normalize(type, config) do
      put_change(changeset, :config, normalized)
    else
      {:error, config_changeset} ->
        message =
          config_changeset
          |> traverse_errors(fn {text, _opts} -> text end)
          |> inspect()

        add_error(changeset, :config, message)

      _ ->
        add_error(changeset, :config, "must be an object")
    end
  end
end
