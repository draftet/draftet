defmodule Backend.Accounts.AuthenticationConnectionTest do
  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias Backend.Accounts.OidcConnection
  alias Backend.Repo

  @ttl_seconds 10 * 60
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "authentication_connection_tests" do
    field :token_hash, :binary
    field :expires_at, :utc_datetime_usec
    field :completed_at, :utc_datetime_usec
    belongs_to :connection, OidcConnection
    belongs_to :requested_by, Backend.Accounts.WorkspaceUser
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def create(%OidcConnection{} = connection, requested_by_id) do
    token = :crypto.strong_rand_bytes(32)
    encoded = Base.url_encode64(token, padding: false)

    test =
      %__MODULE__{}
      |> changeset(%{
        token_hash: :crypto.hash(:sha256, token),
        connection_id: connection.id,
        requested_by_id: requested_by_id,
        expires_at: DateTime.add(DateTime.utc_now(), @ttl_seconds, :second)
      })
      |> Repo.insert!()

    {encoded, test}
  end

  def get_valid_by_token(token) when is_binary(token) do
    with {:ok, decoded} <- Base.url_decode64(token, padding: false) do
      hash = :crypto.hash(:sha256, decoded)

      Repo.one(
        from test in __MODULE__,
          where:
            test.token_hash == ^hash and is_nil(test.completed_at) and
              test.expires_at > ^DateTime.utc_now(),
          preload: [:connection]
      )
    else
      :error -> nil
    end
  end

  def get_valid(id) do
    Repo.one(
      from test in __MODULE__,
        where:
          test.id == ^id and is_nil(test.completed_at) and test.expires_at > ^DateTime.utc_now(),
        preload: [:connection]
    )
  end

  def succeed(%__MODULE__{} = test) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      test |> change(completed_at: now) |> Repo.update!()

      test.connection
      |> OidcConnection.changeset(%{
        last_tested_at: now,
        last_test_error: nil,
        last_tested_by_id: test.requested_by_id
      })
      |> Repo.update!()
    end)
  end

  def fail(%__MODULE__{} = test, reason) do
    now = DateTime.utc_now()
    error = safe_reason(reason)

    Repo.transaction(fn ->
      test |> change(completed_at: now) |> Repo.update!()

      test.connection
      |> OidcConnection.changeset(%{
        last_tested_at: nil,
        last_test_error: error,
        last_tested_by_id: test.requested_by_id
      })
      |> Repo.update!()
    end)
  end

  def changeset(test, attrs) do
    test
    |> cast(attrs, [:token_hash, :connection_id, :requested_by_id, :expires_at, :completed_at])
    |> validate_required([:token_hash, :connection_id, :requested_by_id, :expires_at])
    |> unique_constraint(:token_hash)
  end

  defp safe_reason({name, _detail}) when is_atom(name), do: Atom.to_string(name)
  defp safe_reason(%{__struct__: module}), do: module |> Module.split() |> List.last()
  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason(_), do: "connection_test_failed"
end
