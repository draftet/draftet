defmodule Backend.Accounts.AuthenticationCleanupTest do
  use Backend.DataCase, async: false

  alias Backend.Accounts.AuthenticationCleanup
  alias Backend.Accounts.AuthIdentity
  alias Backend.Accounts.LoginCode
  alias Backend.Accounts.WorkspaceSession
  alias Backend.Agents
  alias Backend.Agents.Grant, as: AgentGrant
  alias Backend.Agents.OAuthClient, as: AgentOAuthClient
  alias Backend.Agents.RefreshToken, as: AgentRefreshToken
  alias Backend.Apps.{OAuthClient, OAuthGrant, OAuthRefreshToken}
  alias Backend.Blocks

  test "deletes every expired authentication record in bounded database batches" do
    workspace = workspace_fixture!()
    workspace_user = workspace_user_fixture!(workspace)

    identity =
      Repo.get_by!(AuthIdentity, workspace_user_id: workspace_user.id, type: "password")

    now = DateTime.utc_now()
    expired_at = DateTime.add(now, -1, :second)
    active_until = DateTime.add(now, 1, :hour)

    expired_session =
      insert_session!(workspace_user.id, identity.id, expired_at)

    active_session =
      insert_session!(workspace_user.id, identity.id, active_until)

    expired_code =
      insert_login_code!(workspace.id, workspace_user.id, identity.id, expired_at)

    active_code =
      insert_login_code!(workspace.id, workspace_user.id, identity.id, active_until)

    {:ok, connection} =
      Backend.Accounts.OIDC.create(workspace, %{
        name: "Cleanup test",
        issuer: "https://identity.example.test",
        clientId: "client-id",
        clientSecret: "secret"
      })

    {_token, connection_test} =
      Backend.Accounts.AuthenticationConnectionTest.create(connection, workspace_user.id)

    Repo.query!(
      "UPDATE authentication_connection_tests SET expires_at = $1 WHERE id = $2",
      [expired_at, Ecto.UUID.dump!(connection_test.id)]
    )

    Repo.query!(
      """
      INSERT INTO authentication_rate_limits (key, count, window_started_at, expires_at)
      VALUES ($1, 1, $2, $3)
      """,
      [:crypto.strong_rand_bytes(32), expired_at, expired_at]
    )

    root = Blocks.create_root_page!(workspace, workspace_user, "Root")
    app = Blocks.create_child!(root, workspace_user, %{type: :app, text: "App", properties: %{}})

    oauth_client =
      Repo.insert!(%OAuthClient{
        workspace_id: workspace.id,
        app_block_id: app.id,
        name: "Cleanup Client",
        redirect_uris: ["https://example.com/cb"],
        created_by: workspace_user.id
      })

    old_cutoff = DateTime.add(now, -31, :day)
    recent_cutoff = DateTime.add(now, -5, :day)

    expired_oauth_code =
      Repo.insert!(%OAuthGrant{
        workspace_id: workspace.id,
        app_block_id: app.id,
        client_id: oauth_client.id,
        user_id: workspace_user.id,
        code_hash: :crypto.strong_rand_bytes(32),
        code_challenge: "challenge-1",
        redirect_uri: "https://example.com/cb",
        code_expires_at: expired_at
      })

    active_oauth_code =
      Repo.insert!(%OAuthGrant{
        workspace_id: workspace.id,
        app_block_id: app.id,
        client_id: oauth_client.id,
        user_id: workspace_user.id,
        code_hash: :crypto.strong_rand_bytes(32),
        code_challenge: "challenge-2",
        redirect_uri: "https://example.com/cb",
        code_expires_at: active_until
      })

    old_revoked_grant =
      Repo.insert!(%OAuthGrant{
        workspace_id: workspace.id,
        app_block_id: app.id,
        client_id: oauth_client.id,
        user_id: workspace_user.id,
        revoked_at: old_cutoff
      })

    recent_revoked_grant =
      Repo.insert!(%OAuthGrant{
        workspace_id: workspace.id,
        app_block_id: app.id,
        client_id: oauth_client.id,
        user_id: workspace_user.id,
        revoked_at: recent_cutoff
      })

    active_grant =
      Repo.insert!(%OAuthGrant{
        workspace_id: workspace.id,
        app_block_id: app.id,
        client_id: oauth_client.id,
        user_id: workspace_user.id
      })

    old_spent_refresh =
      Repo.insert!(%OAuthRefreshToken{
        grant_id: active_grant.id,
        token_hash: :crypto.strong_rand_bytes(32),
        used_at: old_cutoff
      })

    recent_spent_refresh =
      Repo.insert!(%OAuthRefreshToken{
        grant_id: active_grant.id,
        token_hash: :crypto.strong_rand_bytes(32),
        used_at: recent_cutoff
      })

    active_refresh =
      Repo.insert!(%OAuthRefreshToken{
        grant_id: active_grant.id,
        token_hash: :crypto.strong_rand_bytes(32)
      })

    {:ok, agent} = Agents.create_agent(workspace_user, "Cleanup Agent")

    stale_agent_client =
      Repo.insert!(%AgentOAuthClient{
        name: "Stale Orphan Client",
        redirect_uris: ["http://127.0.0.1/cb"],
        inserted_at: DateTime.add(now, -2 * 86_400, :second)
      })

    recent_agent_client =
      Repo.insert!(%AgentOAuthClient{
        name: "Recent Orphan Client",
        redirect_uris: ["http://127.0.0.1/cb"],
        inserted_at: DateTime.add(now, -3600, :second)
      })

    used_agent_client =
      Repo.insert!(%AgentOAuthClient{
        name: "Used Agent Client",
        redirect_uris: ["http://127.0.0.1/cb"],
        inserted_at: DateTime.add(now, -2 * 86_400, :second)
      })

    expired_agent_code =
      Repo.insert!(%AgentGrant{
        workspace_id: workspace.id,
        agent_id: agent.id,
        client_id: used_agent_client.id,
        granted_by: workspace_user.id,
        code_hash: :crypto.strong_rand_bytes(32),
        code_challenge: "challenge",
        redirect_uri: "http://127.0.0.1/cb",
        code_expires_at: expired_at
      })

    old_revoked_agent_grant =
      Repo.insert!(%AgentGrant{
        workspace_id: workspace.id,
        agent_id: agent.id,
        client_id: used_agent_client.id,
        granted_by: workspace_user.id,
        revoked_at: old_cutoff
      })

    active_agent_grant =
      Repo.insert!(%AgentGrant{
        workspace_id: workspace.id,
        agent_id: agent.id,
        client_id: used_agent_client.id,
        granted_by: workspace_user.id
      })

    old_spent_agent_refresh =
      Repo.insert!(%AgentRefreshToken{
        grant_id: active_agent_grant.id,
        token_hash: :crypto.strong_rand_bytes(32),
        used_at: old_cutoff
      })

    active_agent_refresh =
      Repo.insert!(%AgentRefreshToken{
        grant_id: active_agent_grant.id,
        token_hash: :crypto.strong_rand_bytes(32)
      })

    assert %{
             "workspace_sessions" => 1,
             "workspace_login_codes" => 1,
             "authentication_connection_tests" => 1,
             "authentication_rate_limits" => 1,
             "app_oauth_grants" => 2,
             "app_oauth_refresh_tokens" => 1,
             "agent_grants" => 2,
             "agent_refresh_tokens" => 1,
             "oauth_clients" => 1
           } = AuthenticationCleanup.run(expired_before: now, batch_size: 1)

    refute Repo.get_by(WorkspaceSession, token: expired_session.token)
    assert Repo.get_by(WorkspaceSession, token: active_session.token)
    refute Repo.get_by(LoginCode, token: expired_code.token)
    assert Repo.get_by(LoginCode, token: active_code.token)

    refute Repo.get(OAuthGrant, expired_oauth_code.id)
    assert Repo.get(OAuthGrant, active_oauth_code.id)
    refute Repo.get(OAuthGrant, old_revoked_grant.id)
    assert Repo.get(OAuthGrant, recent_revoked_grant.id)
    assert Repo.get(OAuthGrant, active_grant.id)

    refute Repo.get(OAuthRefreshToken, old_spent_refresh.id)
    assert Repo.get(OAuthRefreshToken, recent_spent_refresh.id)
    assert Repo.get(OAuthRefreshToken, active_refresh.id)

    refute Repo.get(AgentGrant, expired_agent_code.id)
    refute Repo.get(AgentGrant, old_revoked_agent_grant.id)
    assert Repo.get(AgentGrant, active_agent_grant.id)
    refute Repo.get(AgentRefreshToken, old_spent_agent_refresh.id)
    assert Repo.get(AgentRefreshToken, active_agent_refresh.id)
    refute Repo.get(AgentOAuthClient, stale_agent_client.id)
    assert Repo.get(AgentOAuthClient, recent_agent_client.id)
    assert Repo.get(AgentOAuthClient, used_agent_client.id)
  end

  test "returns zero counts when nothing has expired" do
    assert %{
             "workspace_sessions" => 0,
             "workspace_login_codes" => 0,
             "authentication_connection_tests" => 0,
             "authentication_rate_limits" => 0,
             "app_oauth_grants" => 0,
             "app_oauth_refresh_tokens" => 0,
             "agent_grants" => 0,
             "agent_refresh_tokens" => 0,
             "oauth_clients" => 0
           } = AuthenticationCleanup.run()
  end

  defp insert_session!(workspace_user_id, auth_identity_id, expires_at) do
    Repo.insert!(%WorkspaceSession{
      token: :crypto.strong_rand_bytes(32),
      workspace_user_id: workspace_user_id,
      auth_identity_id: auth_identity_id,
      expires_at: expires_at
    })
  end

  defp insert_login_code!(workspace_id, workspace_user_id, auth_identity_id, expires_at) do
    Repo.insert!(%LoginCode{
      token: :crypto.strong_rand_bytes(32),
      workspace_id: workspace_id,
      workspace_user_id: workspace_user_id,
      auth_identity_id: auth_identity_id,
      expires_at: expires_at
    })
  end
end
