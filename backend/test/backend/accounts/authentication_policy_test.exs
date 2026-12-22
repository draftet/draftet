defmodule Backend.Accounts.AuthenticationPolicyTest do
  use Backend.DataCase

  alias Backend.Accounts
  alias Backend.Accounts.{AuthenticationPolicy, AuthIdentity, OIDC, OidcConnection}
  alias Backend.Repo

  setup do
    workspace = Backend.Workspaces.create_workspace!(%{name: "Policy Workspace"})

    {:ok, {owner, owner_identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Owner",
        email: "owner@example.test",
        password: "very-secure-password",
        account_type: "owner"
      })

    {:ok, {member, member_identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Member",
        email: "member@example.test",
        password: "very-secure-password"
      })

    {:ok, connection} =
      OIDC.create(workspace, %{
        name: "Company SSO",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "top-secret"
      })

    connection =
      connection
      |> OidcConnection.changeset(%{status: "active", last_tested_at: DateTime.utc_now()})
      |> Repo.update!()

    oidc_identity =
      %AuthIdentity{workspace_id: workspace.id, workspace_user_id: member.id}
      |> AuthIdentity.changeset(%{
        type: "oidc",
        connection_id: connection.id,
        external_subject: "member-subject"
      })
      |> Repo.insert!()

    %{
      workspace: workspace,
      owner: owner,
      owner_identity: owner_identity,
      member: member,
      member_identity: member_identity,
      oidc_identity: oidc_identity,
      connection: connection
    }
  end

  test "requiring SSO revokes member password sessions but preserves SSO and owner recovery sessions",
       context do
    owner_token = Accounts.generate_workspace_session(context.owner, context.owner_identity.id)

    member_password_token =
      Accounts.generate_workspace_session(context.member, context.member_identity.id)

    member_sso_token =
      Accounts.generate_workspace_session(context.member, context.oidc_identity.id)

    assert {:ok, workspace} = AuthenticationPolicy.update(context.workspace, "sso_required")
    assert workspace.authentication_policy == "sso_required"

    assert Accounts.get_workspace_user_by_session_token(owner_token)
    refute Accounts.get_workspace_user_by_session_token(member_password_token)
    assert Accounts.get_workspace_user_by_session_token(member_sso_token)

    assert Accounts.authenticate(
             context.workspace.slug,
             context.owner.email,
             "very-secure-password"
           )

    refute Accounts.authenticate(
             context.workspace.slug,
             context.member.email,
             "very-secure-password"
           )

    assert {:error, :invalid_credentials} =
             Accounts.authenticate_session(
               context.workspace.slug,
               context.member.email,
               "very-secure-password"
             )

    assert {:ok, {owner, recovery_token}} =
             Accounts.authenticate_session(
               context.workspace.slug,
               context.owner.email,
               "very-secure-password"
             )

    assert owner.id == context.owner.id
    assert Accounts.get_workspace_user_by_session_token(recovery_token)
  end

  test "requiring SSO fails without an active connection", context do
    assert {:ok, connection} = OIDC.disable(context.connection)
    assert connection.status == "disabled"

    assert {:error, :active_sso_connection_required} =
             AuthenticationPolicy.update(context.workspace, "sso_required")
  end

  test "the last active connection cannot be disabled or deleted while SSO is required",
       context do
    assert {:ok, _workspace} = AuthenticationPolicy.update(context.workspace, "sso_required")

    assert {:error, :last_required_sso_connection} =
             OIDC.disable(context.connection)

    assert {:error, :last_required_sso_connection} = OIDC.delete(context.connection)

    assert {:error, :last_required_sso_connection} =
             OIDC.update(context.connection, %{issuer: "https://replacement.example.test"})

    assert OIDC.get!(context.workspace.id, context.connection.id)
  end
end
