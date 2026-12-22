defmodule Backend.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use Backend.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      alias Backend.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Backend.DataCase
    end
  end

  setup tags do
    Backend.DataCase.setup_sandbox(tags)
    :ok
  end

  @doc """
  Sets up the sandbox based on the test tags.
  """
  def setup_sandbox(tags) do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Backend.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
  end

  @doc """
  A helper that transforms changeset errors into a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  @doc """
  The stored (wire format) value of a cell of a row (`table_rows`), or `nil` when empty.
  Numbers are `Decimal`s.
  """
  def cell_value(row_id, field_id) do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Backend.Repo,
        "SELECT (cell_values -> $2::text)::text FROM table_rows WHERE id = $1",
        [Ecto.UUID.dump!(row_id), field_id]
      )

    case rows do
      [[json]] when is_binary(json) -> Jason.decode!(json, floats: :decimals)
      _ -> nil
    end
  end

  @doc """
  Every relation link stored in rows' cells: `%{source_table_id, source_row_id,
  source_field_id, target_row_id}`, each row's links in their order.
  """
  def relation_edges do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Backend.Repo,
        """
        SELECT row.table_id::text, row.id::text, field.id::text, target.id
        FROM table_rows AS row
        JOIN table_fields AS field ON field.table_id = row.table_id AND field.type = 'relation'
        CROSS JOIN LATERAL jsonb_array_elements_text(
          CASE WHEN jsonb_typeof(row.cell_values -> field.id::text) = 'array'
            THEN row.cell_values -> field.id::text ELSE '[]' END) WITH ORDINALITY AS target(id, at)
        ORDER BY row.id, field.id, target.at
        """,
        []
      )

    for [table, row, field, target] <- rows,
        do: %{
          source_table_id: table,
          source_row_id: row,
          source_field_id: field,
          target_row_id: target
        }
  end

  @doc "The number of non-empty cells of a field, or of all fields when `nil`."
  def cell_count(field_id \\ nil) do
    %{rows: [[count]]} =
      Ecto.Adapters.SQL.query!(
        Backend.Repo,
        """
        SELECT count(*) FROM table_rows, jsonb_object_keys(cell_values) AS key
        WHERE $1::text IS NULL OR key = $1::text
        """,
        [field_id]
      )

    count
  end

  @doc "Sets a cell to a normalized value without the checks of `Backend.Tables.set_cell!/3`."
  def put_cell!(workspace_id, actor_id, row_id, %Backend.Tables.Field{} = field, value) do
    Backend.Tables.RowValues.put!(workspace_id, actor_id, field.table_id, row_id, field, value)
  end

  def workspace_fixture!(name \\ "Test Workspace") do
    Backend.Workspaces.create_workspace!(%{name: name})
  end

  def workspace_user_fixture!(workspace, attrs \\ %{}) do
    email = Map.get(attrs, :email, "user-#{System.unique_integer([:positive])}@example.local")

    {:ok, {workspace_user, _identity}} =
      Backend.Accounts.register_workspace_user(workspace, %{
        name: Map.get(attrs, :name, "Test User"),
        email: email,
        password: Map.get(attrs, :password, "very-secure-password"),
        account_type: Map.get(attrs, :account_type, "member")
      })

    workspace_user
  end
end
