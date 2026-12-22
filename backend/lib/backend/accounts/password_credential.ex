defmodule Backend.Accounts.PasswordCredential do
  use Ecto.Schema
  import Ecto.Changeset

  @password_min_length 12
  @password_max_length 4096
  @password_hash_opts [digest: :sha256]

  @primary_key false
  @foreign_key_type :binary_id
  schema "workspace_password_credentials" do
    belongs_to :auth_identity, Backend.Accounts.AuthIdentity, primary_key: true
    field :password, :string, virtual: true, redact: true
    field :hashed_password, :string, redact: true

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(credential, attrs) do
    credential
    |> cast(attrs, [:password])
    |> validate_required([:auth_identity_id, :password])
    |> validate_length(:password, min: @password_min_length, max: @password_max_length)
    |> hash_password()
  end

  def password_max_length, do: @password_max_length

  def valid_password?(%__MODULE__{hashed_password: hashed_password}, password)
      when is_binary(hashed_password) and byte_size(password) > 0 do
    Pbkdf2.verify_pass(password, hashed_password)
  end

  def valid_password?(_, _) do
    Pbkdf2.no_user_verify()
    false
  end

  defp hash_password(changeset) do
    password = get_change(changeset, :password)

    if password && changeset.valid? do
      changeset
      |> put_change(:hashed_password, Pbkdf2.hash_pwd_salt(password, @password_hash_opts))
      |> delete_change(:password)
    else
      changeset
    end
  end
end
