defmodule Backend.Agents.OAuth do
  @moduledoc """
  n as an OAuth 2.1 authorization server for agents. Programs register
  themselves (RFC 7591) as public clients, and someone who manages the workspace's apps lets one
  act as an agent (`authorize/2`): an existing one, or one made for it. The program exchanges the
  code with its PKCE verifier for an access token (an hour) and a refresh token, which changes each
  time it is used. Each authorization is a connection of the agent (`Backend.Agents.Grant`),
  revocable, which ends its tokens too.
  """

  import Ecto.Query

  alias Backend.Agents
  alias Backend.Agents.{Agent, Grant, OAuthClient, RefreshToken}
  alias Backend.Accounts.WorkspaceUser
  alias Backend.{Authz, Repo, Workspaces}

  @access_max_age 60 * 60
  @code_max_age 10 * 60
  @spent_kept_days 30

  def access_max_age, do: @access_max_age

  # Clients

  @doc "Registers a client: `client_name` and its `redirect_uris` (loopback http, or https)."
  def register_client(params) do
    name = params |> Map.get("client_name") |> to_string() |> String.trim()
    uris = Map.get(params, "redirect_uris")

    cond do
      not is_list(uris) or uris == [] or length(uris) > 10 ->
        {:error, "invalid_redirect_uri", "redirect_uris must list where to send the code"}

      not Enum.all?(uris, &allowed_redirect?/1) ->
        {:error, "invalid_redirect_uri",
         "redirect_uris must be on a loopback address over http, or use https"}

      true ->
        {:ok,
         Repo.insert!(%OAuthClient{
           name: if(name == "", do: "Unnamed program", else: String.slice(name, 0, 100)),
           redirect_uris: uris
         })}
    end
  end

  defp allowed_redirect?(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{scheme: "https", host: host, fragment: nil} when is_binary(host) and host != "" -> true
      %URI{scheme: "http", host: host, fragment: nil} -> loopback?(host)
      _ -> false
    end
  end

  defp allowed_redirect?(_uri), do: false

  defp loopback?(host), do: host in ["127.0.0.1", "localhost", "::1", "[::1]"]

  def get_client(client_id) do
    with {:ok, id} <- Ecto.UUID.cast(client_id),
         %OAuthClient{} = client <- Repo.get(OAuthClient, id) do
      {:ok, client}
    else
      _ -> {:error, :invalid_client}
    end
  end

  @doc """
  Whether `uri` is one of the client's: exactly, or on a loopback address with any port
  (RFC 8252: a program listens on whatever port is free).
  """
  def redirect_allowed?(%OAuthClient{redirect_uris: uris}, uri) when is_binary(uri) do
    given = URI.parse(uri)

    Enum.any?(uris, fn registered ->
      registered == uri or
        (given.scheme == "http" and loopback?(given.host) and
           without_port(URI.parse(registered)) == without_port(given))
    end)
  end

  def redirect_allowed?(_client, _uri), do: false

  defp without_port(%URI{} = uri), do: {uri.scheme, uri.host, uri.path, uri.query}

  # Authorization

  @doc """
  `user` lets a client act as an agent: `agentId` an existing one, or `agentName` a new one.
  Answers the code to send back to the client's `redirect_uri`.
  """
  def authorize(user, params) do
    workspace = Workspaces.get_workspace!(user.workspace_id)
    challenge = params["code_challenge"]

    with {:ok, client} <- get_client(params["client_id"]),
         true <- redirect_allowed?(client, params["redirect_uri"]) || {:error, :invalid_redirect},
         true <- params["code_challenge_method"] == "S256" || {:error, :invalid_challenge},
         true <-
           (is_binary(challenge) and byte_size(challenge) in 43..128) ||
             {:error, :invalid_challenge} do
      code = random_token()

      # A new agent's page is written with its events.
      Backend.Events.transaction(fn ->
        agent = authorized_agent!(user, params)

        Repo.insert!(%Grant{
          workspace_id: workspace.id,
          agent_id: agent.id,
          client_id: client.id,
          granted_by: user.id,
          code_hash: hash(code),
          code_challenge: challenge,
          redirect_uri: params["redirect_uri"],
          code_expires_at: DateTime.add(DateTime.utc_now(), @code_max_age)
        })

        code
      end)
    end
  end

  defp authorized_agent!(user, params) do
    access_mode =
      case params["accessMode"] do
        nil -> nil
        "" -> nil
        mode when is_binary(mode) ->
          if mode in Agent.access_modes(), do: mode, else: Repo.rollback(:invalid_access_mode)

        _ ->
          Repo.rollback(:invalid_access_mode)
      end

    case params do
      %{"agentId" => id} when is_binary(id) ->
        case Agents.agent_for(user, id, :manage_resource) do
          {:ok, agent} ->
            if Agent.personal?(agent) and agent.owner_id != user.id do
              Repo.rollback(:forbidden)
            end

            if access_mode && access_mode != agent.access_mode do
              case Agents.update_agent(user, agent.id, %{"accessMode" => access_mode}) do
                {:ok, updated} -> updated
                {:error, reason} -> Repo.rollback(reason)
              end
            else
              agent
            end

          error ->
            Repo.rollback(elem(error, 1))
        end

      # A new agent's page goes in the user's private space; they share it from there.
      %{"agentName" => name} when is_binary(name) ->
        case String.trim(name) do
          "" ->
            Repo.rollback(:invalid_name)

          name ->
            opts = if access_mode, do: [access_mode: access_mode], else: []

            case Agents.create_agent(user, String.slice(name, 0, 100), opts) do
              {:ok, agent} -> agent
              {:error, reason} -> Repo.rollback(reason)
            end
        end

      _ ->
        Repo.rollback(:invalid_agent)
    end
  end

  # Tokens

  @doc "Exchanges a code (`authorization_code` grant) for tokens; a code works once."
  def exchange_code(params) do
    with code when is_binary(code) <- params["code"] do
      Repo.transaction(fn ->
        grant =
          Repo.one(
            from g in Grant,
              where: g.code_hash == ^hash(code) and is_nil(g.revoked_at),
              lock: "FOR UPDATE"
          )

        if grant && params["client_id"] == grant.client_id &&
             params["redirect_uri"] == grant.redirect_uri &&
             DateTime.compare(grant.code_expires_at, DateTime.utc_now()) == :gt &&
             pkce_valid?(params["code_verifier"], grant.code_challenge) do
          issue_tokens!(grant, nil, code_hash: nil, code_challenge: nil, code_expires_at: nil)
        else
          Repo.rollback("invalid_grant")
        end
      end)
    else
      _ -> {:error, "invalid_grant"}
    end
  end

  @doc """
  New tokens for a refresh token (`refresh_token` grant), which is used up. The one used last
  works again while the one it gave was never used (its answer was lost); any other used one
  revokes the grant, as someone else has it (OAuth 2.1, section 4.3.1).
  """
  def refresh(params) do
    with token when is_binary(token) <- params["refresh_token"],
         %RefreshToken{} = presented <- Repo.get_by(RefreshToken, token_hash: hash(token)) do
      Repo.transaction(fn ->
        grant =
          Repo.one(
            from g in Grant,
              where: g.id == ^presented.grant_id and is_nil(g.revoked_at),
              lock: "FOR UPDATE"
          )

        presented = Repo.reload!(presented)

        cond do
          grant == nil or params["client_id"] not in [nil, grant.client_id] ->
            Repo.rollback("invalid_grant")

          presented.used_at == nil ->
            spend!(presented)
            issue_tokens!(grant, presented.id, [])

          child = unused_child(presented) ->
            spend!(child)
            issue_tokens!(grant, presented.id, [])

          true ->
            revoke_row!(grant)
            :reused
        end
      end)
      |> case do
        {:ok, :reused} ->
          disconnect(presented.grant_id)
          {:error, "invalid_grant"}

        result ->
          result
      end
    else
      _ -> {:error, "invalid_grant"}
    end
  end

  defp unused_child(token),
    do: Repo.one(from t in RefreshToken, where: t.parent_id == ^token.id and is_nil(t.used_at))

  defp spend!(token),
    do: token |> Ecto.Changeset.change(used_at: DateTime.utc_now()) |> Repo.update!()

  defp issue_tokens!(grant, parent_id, changes) do
    refresh_token = random_token()
    now = DateTime.utc_now()

    Repo.insert!(%RefreshToken{
      grant_id: grant.id,
      parent_id: parent_id,
      token_hash: hash(refresh_token)
    })

    # Used ones are kept a while to notice reuse.
    Repo.delete_all(
      from t in RefreshToken,
        where:
          t.grant_id == ^grant.id and not is_nil(t.used_at) and
            t.used_at < ^DateTime.add(now, -@spent_kept_days, :day)
    )

    grant
    |> Ecto.Changeset.change(Keyword.put(changes, :last_used_at, now))
    |> Repo.update!()

    expires_at = DateTime.to_unix(now) + @access_max_age

    %{
      access_token:
        Phoenix.Token.sign(BackendWeb.Endpoint, "agent access", %{
          "grant" => grant.id,
          "exp" => expires_at
        }),
      token_type: "Bearer",
      expires_in: @access_max_age,
      refresh_token: refresh_token
    }
  end

  defp pkce_valid?(verifier, challenge) when is_binary(verifier) and is_binary(challenge) do
    Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false) == challenge
  end

  defp pkce_valid?(_verifier, _challenge), do: false

  @doc """
  The connection an access token belongs to, with its agent, the agent's user and when the token
  expires, while neither is revoked or deactivated.
  """
  def verify_access_token(token) when is_binary(token) do
    with {:ok, %{"grant" => grant_id, "exp" => expires_at}} <-
           Phoenix.Token.verify(BackendWeb.Endpoint, "agent access", token,
             max_age: @access_max_age
           ),
         {:ok, access} <- verify_grant(grant_id) do
      {:ok, Map.put(access, :expires_at, expires_at)}
    else
      _ -> {:error, :invalid_token}
    end
  end

  def verify_access_token(_token), do: {:error, :invalid_token}

  @doc """
  The grant, its agent and the agent's user, while the grant holds: not revoked, the agent active
  and its page not deleted, and who allowed it still manages the agent's page.
  """
  def verify_grant(grant_id) do
    with %Grant{revoked_at: nil} = grant <- Repo.get(Grant, grant_id),
         %Agent{user: %{status: "active"}, block: %{alive: true}} = agent <-
           Repo.one(from a in Agent, where: a.id == ^grant.agent_id, preload: [:user, :block]),
         %WorkspaceUser{status: "active"} = granter <-
           grant.granted_by && Repo.get(WorkspaceUser, grant.granted_by),
         true <- not Agent.personal?(agent) or grant.granted_by == agent.owner_id,
         true <-
           Authz.with_fresh_cache(fn -> Authz.can?(granter, :manage_resource, agent.block) end) do
      {:ok, %{grant: grant, agent: agent, user: agent.user}}
    else
      _ -> {:error, :invalid_token}
    end
  end

  @doc "Revokes the connection a refresh or access token belongs to (RFC 7009: unknown tokens are fine)."
  def revoke_token(token) when is_binary(token) do
    grant =
      case Repo.get_by(RefreshToken, token_hash: hash(token)) do
        %RefreshToken{grant_id: id} ->
          Repo.get(Grant, id)

        nil ->
          case verify_access_token(token) do
            {:ok, %{grant: grant}} -> grant
            _ -> nil
          end
      end

    if grant, do: revoke!(grant), else: :ok
  end

  def revoke_token(_token), do: :ok

  # Connections, as people see them

  @doc "The agent's connections, for those who manage it."
  def list_grants(user, agent_id) do
    with {:ok, agent} <- Agents.agent_for(user, agent_id, :manage_resource) do
      {:ok,
       Repo.all(
         from g in Grant,
           where: g.agent_id == ^agent.id and is_nil(g.revoked_at) and is_nil(g.code_hash),
           order_by: [desc: g.inserted_at],
           preload: [:client, :granter]
       )}
    end
  end

  def revoke_grant(user, agent_id, grant_id) do
    with {:ok, agent} <- Agents.agent_for(user, agent_id, :manage_resource),
         {:ok, grant_id} <- Ecto.UUID.cast(grant_id) |> ok_or_not_found(),
         %Grant{} = grant <- Repo.get_by(Grant, id: grant_id, agent_id: agent.id) do
      revoke!(grant)
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp ok_or_not_found({:ok, value}), do: {:ok, value}
  defp ok_or_not_found(:error), do: {:error, :not_found}

  defp revoke!(grant) do
    revoke_row!(grant)
    disconnect(grant.id)
  end

  defp revoke_row!(grant),
    do: grant |> Ecto.Changeset.change(revoked_at: DateTime.utc_now()) |> Repo.update!()

  # Its socket closes at once (`BackendWeb.AgentSocket.id/1`).
  defp disconnect(grant_id) do
    BackendWeb.Endpoint.broadcast("agent_grant:#{grant_id}", "disconnect", %{})
    :ok
  end

  def serialize_grant(%Grant{} = grant) do
    %{
      id: grant.id,
      clientName: grant.client.name,
      grantedBy: grant.granter && %{id: grant.granter.id, name: grant.granter.name},
      lastUsedAt: grant.last_used_at,
      insertedAt: grant.inserted_at
    }
  end

  defp random_token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  defp hash(token), do: :crypto.hash(:sha256, token)
end
