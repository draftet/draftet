defmodule Backend.Accounts.OIDCTest do
  use Backend.DataCase

  alias Backend.Accounts
  alias Backend.Accounts.{AuthIdentity, FederatedLogin, OIDC, SecretBox, WorkspaceUser}
  alias Backend.Repo

  setup do
    workspace = Backend.Workspaces.create_workspace!(%{name: "OIDC Workspace"})

    {:ok, connection} =
      OIDC.create(workspace, %{
        name: "Company SSO",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "top-secret",
        jitProvisioning: false,
        scopes: ["email", "profile"]
      })

    %{workspace: workspace, connection: connection}
  end

  test "stores the client secret encrypted and never serializes it", %{connection: connection} do
    refute connection.encrypted_client_secret == "top-secret"
    assert {:ok, "top-secret"} = SecretBox.decrypt(connection.encrypted_client_secret)
    refute Map.has_key?(OIDC.serialize(connection), :clientSecret)
    assert "openid" in connection.scopes
  end

  test "binds a verified OIDC subject to an invited workspace user", %{
    workspace: workspace,
    connection: connection
  } do
    {:ok, invited} =
      Accounts.create_workspace_user(workspace, %{
        email: "invited@example.test",
        name: "Invited",
        status: "invited"
      })

    assert {:ok, code, workspace_slug} =
             OIDC.finish_login(connection, %{
               "sub" => "provider-user-1",
               "email" => "INVITED@example.test",
               "email_verified" => true
             })

    assert workspace_slug == workspace.slug
    assert Repo.get!(WorkspaceUser, invited.id).status == "active"
    assert {:ok, {user, identity}} = FederatedLogin.consume_login_code(code)
    assert user.id == invited.id
    assert identity.external_subject == "provider-user-1"
    assert identity.connection_id == connection.id
    assert {:error, :invalid_login_code} = FederatedLogin.consume_login_code(code)
  end

  test "does not create an unprovisioned user when JIT is disabled", %{connection: connection} do
    assert {:error, :not_provisioned} =
             OIDC.finish_login(connection, %{
               "sub" => "unknown",
               "email" => "unknown@example.test",
               "email_verified" => true
             })
  end

  test "JIT creates an active workspace-local member", %{
    workspace: workspace,
    connection: connection
  } do
    {:ok, connection} = OIDC.update(connection, %{jitProvisioning: true})

    assert {:ok, _code, _slug} =
             OIDC.finish_login(connection, %{
               "sub" => "jit-user",
               "email" => "jit@example.test",
               "email_verified" => true,
               "name" => "JIT User"
             })

    user = Repo.get_by!(WorkspaceUser, workspace_id: workspace.id, email: "jit@example.test")
    assert user.status == "active"
    assert user.source == "sso"
    assert user.name == "JIT User"

    assert Repo.get_by!(AuthIdentity,
             workspace_user_id: user.id,
             connection_id: connection.id,
             external_subject: "jit-user"
           )
  end

  test "refuses to link a new subject using an unverified email", %{connection: connection} do
    assert {:error, :email_not_verified} =
             OIDC.finish_login(connection, %{
               "sub" => "unverified",
               "email" => "user@example.test",
               "email_verified" => false
             })
  end

  test "an already linked suspended user cannot sign in", %{
    workspace: workspace,
    connection: connection
  } do
    {:ok, {user, _password_identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Member",
        email: "member@example.test",
        password: "very-secure-password"
      })

    identity =
      %AuthIdentity{workspace_id: workspace.id, workspace_user_id: user.id}
      |> AuthIdentity.changeset(%{
        type: "oidc",
        connection_id: connection.id,
        external_subject: "member-subject"
      })
      |> Repo.insert!()

    user |> WorkspaceUser.changeset(%{status: "suspended"}) |> Repo.update!()

    assert {:error, :inactive_user} =
             OIDC.finish_login(connection, %{"sub" => identity.external_subject})
  end

  test "changing the provider invalidates old bindings and sessions", %{
    workspace: workspace,
    connection: connection
  } do
    {:ok, {user, _password_identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Member",
        email: "member@example.test",
        password: "very-secure-password"
      })

    identity =
      %AuthIdentity{workspace_id: workspace.id, workspace_user_id: user.id}
      |> AuthIdentity.changeset(%{
        type: "oidc",
        connection_id: connection.id,
        external_subject: "old-issuer-subject"
      })
      |> Repo.insert!()

    token = Accounts.generate_workspace_session(user, identity.id)
    assert Accounts.get_workspace_user_by_session_token(token)

    assert {:ok, _connection} =
             OIDC.update(connection, %{issuer: "https://new-identity.example.test"})

    refute Repo.get(AuthIdentity, identity.id)
    refute Accounts.get_workspace_user_by_session_token(token)
  end
end
