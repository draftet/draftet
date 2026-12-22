defmodule Backend.Accounts.WorkspaceUserTest do
  use Backend.DataCase, async: true

  alias Backend.Accounts.PasswordCredential

  @valid_password "very-secure-password"

  test "hashes passwords with PBKDF2-SHA256 and configured rounds" do
    hash = hashed_password_for(@valid_password)

    assert hash =~ "$pbkdf2-sha256$"
    assert hash =~ "$#{Application.fetch_env!(:pbkdf2_elixir, :rounds)}$"

    assert PasswordCredential.valid_password?(
             %PasswordCredential{hashed_password: hash},
             @valid_password
           )
  end

  test "uses a random salt for each password hash" do
    first_hash = hashed_password_for(@valid_password)
    second_hash = hashed_password_for(@valid_password)

    refute first_hash == second_hash

    assert PasswordCredential.valid_password?(
             %PasswordCredential{hashed_password: first_hash},
             @valid_password
           )

    assert PasswordCredential.valid_password?(
             %PasswordCredential{hashed_password: second_hash},
             @valid_password
           )
  end

  test "rejects passwords above the explicit maximum length" do
    password = String.duplicate("a", PasswordCredential.password_max_length() + 1)

    changeset =
      PasswordCredential.changeset(
        %PasswordCredential{auth_identity_id: Ecto.UUID.generate()},
        %{password: password}
      )

    refute changeset.valid?
    assert %{password: ["should be at most 4096 character(s)"]} = errors_on(changeset)
  end

  defp hashed_password_for(password) do
    changeset =
      PasswordCredential.changeset(
        %PasswordCredential{auth_identity_id: Ecto.UUID.generate()},
        %{password: password}
      )

    assert changeset.valid?
    Ecto.Changeset.get_change(changeset, :hashed_password)
  end
end
