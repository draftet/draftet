defmodule Backend.Apps.OAuth do
  @moduledoc """
  OAuth 2.1 + PKCE authorization for external app clients (e.g. a Next.js or mobile frontend).
  App managers configure OAuth clients and their allowed redirect URIs directly on the App page.
  Workspace users sign in through `/oauth/app/authorize` to grant a client a per-user access
  token (1 hour) and rotating refresh token. External OAuth tokens can call ONLY the app's
  `public` functions and always run with `ctx.auth` set to the consenting user — clearly
  distinct from full-access external server keys (`dk_server_...`).
  """

  import Ecto.Query

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Apps
  alias Backend.Apps.{OAuthClient, OAuthGrant, OAuthRefreshToken}
  alias Backend.Blocks.Block
  alias Backend.{Authz, Repo}

  @access_max_age 60 * 60
  @code_max_age 10 * 60
  @spent_kept_days 30
  @max_redirect_uris 20

  def access_max_age, do: @access_max_age

  ## Admin management of OAuth clients & grants (on the App page)

  def list_clients(app_block_id) do
    Repo.all(
      from c in OAuthClient,
        where: c.app_block_id == ^app_block_id,
        order_by: [desc: c.inserted_at]
    )
    |> Enum.map(&serialize_client/1)
  end

  def create_client!(actor, %Block{type: :app} = app_block, attrs) do
    unless Apps.can_manage_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)

    name = normalize_name!(Map.get(attrs, "name"))
    redirect_uris = normalize_redirect_uris!(Map.get(attrs, "redirectUris"))

    %OAuthClient{}
    |> OAuthClient.changeset(%{
      workspace_id: app_block.workspace_id,
      app_block_id: app_block.id,
      name: name,
      redirect_uris: redirect_uris,
      created_by: actor.id
    })
    |> Repo.insert!()
  end

  def update_client!(actor, %Block{type: :app} = app_block, client_id, attrs) do
    unless Apps.can_manage_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)

    client =
      Repo.get_by!(OAuthClient,
        id: client_id,
        app_block_id: app_block.id,
        workspace_id: app_block.workspace_id
      )

    changes =
      %{}
      |> then(fn acc ->
        if Map.has_key?(attrs, "name"),
          do: Map.put(acc, :name, normalize_name!(attrs["name"])),
          else: acc
      end)
      |> then(fn acc ->
        if Map.has_key?(attrs, "redirectUris"),
          do: Map.put(acc, :redirect_uris, normalize_redirect_uris!(attrs["redirectUris"])),
          else: acc
      end)

    client
    |> OAuthClient.changeset(changes)
    |> Repo.update!()
  end

  def delete_client!(actor, %Block{type: :app} = app_block, client_id) do
    unless Apps.can_manage_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)

    client =
      Repo.get_by!(OAuthClient,
        id: client_id,
        app_block_id: app_block.id,
        workspace_id: app_block.workspace_id
      )

    Repo.delete!(client)
    :ok
  end

  def list_grants(app_block_id) do
    Repo.all(
      from g in OAuthGrant,
        where: g.app_block_id == ^app_block_id and is_nil(g.revoked_at) and is_nil(g.code_hash),
        order_by: [desc: g.inserted_at],
        preload: [:client, :user]
    )
    |> Enum.map(&serialize_grant/1)
  end

  def revoke_grant!(actor, %Block{type: :app} = app_block, grant_id) do
    unless Apps.can_manage_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)

    grant =
      Repo.get_by!(OAuthGrant,
        id: grant_id,
        app_block_id: app_block.id,
        workspace_id: app_block.workspace_id
      )

    revoke_row!(grant)
    :ok
  end

  def serialize_client(%OAuthClient{} = client) do
    %{
      id: client.id,
      appId: client.app_block_id,
      name: client.name,
      redirectUris: client.redirect_uris,
      insertedAt: client.inserted_at
    }
  end

  def serialize_grant(%OAuthGrant{} = grant) do
    %{
      id: grant.id,
      clientId: grant.client_id,
      clientName: grant.client && grant.client.name,
      user: grant.user && %{id: grant.user.id, name: grant.user.name, email: grant.user.email},
      lastUsedAt: grant.last_used_at,
      insertedAt: grant.inserted_at
    }
  end

  ## OAuth 2.1 + PKCE flow

  def get_client(client_id) do
    with {:ok, id} <- Ecto.UUID.cast(client_id),
         %OAuthClient{} = client <- Repo.get(OAuthClient, id),
         %Block{type: :app, alive: true} = app_block <- Repo.get(Block, client.app_block_id) do
      {:ok, client, app_block}
    else
      _ -> {:error, :invalid_client}
    end
  end

  def redirect_allowed?(%OAuthClient{redirect_uris: uris}, uri) when is_binary(uri) do
    given = URI.parse(uri)

    Enum.any?(uris, fn registered ->
      registered == uri or
        (given.scheme == "http" and loopback?(given.host) and
           without_port(URI.parse(registered)) == without_port(given))
    end)
  end

  def redirect_allowed?(_client, _uri), do: false

  @doc """
  Returns true when `origin` matches the origin of a registered `redirect_uri`
  on an OAuth client belonging to `app_id` (and the app is alive).
  """
  def origin_allowed_for_app?(app_id, origin) when is_binary(app_id) and is_binary(origin) do
    with {:ok, normalized} <- normalize_origin(origin),
         {:ok, uuid} <- Ecto.UUID.cast(app_id) do
      from(c in OAuthClient,
        join: b in Block,
        on: b.id == c.app_block_id,
        where: c.app_block_id == ^uuid and b.type == :app and b.alive == true,
        select: c.redirect_uris
      )
      |> Repo.all()
      |> any_uri_matches_origin?(normalized)
    else
      _ -> false
    end
  end

  def origin_allowed_for_app?(_app_id, _origin), do: false

  @doc """
  Returns true when `origin` matches the origin of any registered `redirect_uri`
  on any alive app's OAuth client (used for `/api/app/oauth/token` and `/revoke`).
  """
  def origin_allowed?(origin) when is_binary(origin) do
    case normalize_origin(origin) do
      {:ok, normalized} ->
        from(c in OAuthClient,
          join: b in Block,
          on: b.id == c.app_block_id,
          where: b.type == :app and b.alive == true,
          select: c.redirect_uris
        )
        |> Repo.all()
        |> any_uri_matches_origin?(normalized)

      :error ->
        false
    end
  end

  def origin_allowed?(_origin), do: false

  def authorize(%WorkspaceUser{} = user, params) do
    challenge = params["code_challenge"]

    with {:ok, client, app_block} <- get_client(params["client_id"]),
         true <- app_block.workspace_id == user.workspace_id || {:error, :forbidden},
         true <-
           Authz.with_fresh_cache(fn -> Authz.can?(user, :view, app_block) end) ||
             {:error, :forbidden},
         true <- redirect_allowed?(client, params["redirect_uri"]) || {:error, :invalid_redirect},
         true <- params["code_challenge_method"] == "S256" || {:error, :invalid_challenge},
         true <-
           (is_binary(challenge) and byte_size(challenge) in 43..128) ||
             {:error, :invalid_challenge} do
      code = random_token()

      Repo.insert!(%OAuthGrant{
        workspace_id: app_block.workspace_id,
        app_block_id: app_block.id,
        client_id: client.id,
        user_id: user.id,
        code_hash: hash(code),
        code_challenge: challenge,
        redirect_uri: params["redirect_uri"],
        code_expires_at: DateTime.add(DateTime.utc_now(), @code_max_age)
      })

      {:ok, code}
    end
  end

  def exchange_code(params) do
    with code when is_binary(code) <- params["code"] do
      Repo.transaction(fn ->
        grant =
          Repo.one(
            from g in OAuthGrant,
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

  def refresh(params) do
    with token when is_binary(token) <- params["refresh_token"],
         %OAuthRefreshToken{} = presented <- Repo.get_by(OAuthRefreshToken, token_hash: hash(token)) do
      Repo.transaction(fn ->
        grant =
          Repo.one(
            from g in OAuthGrant,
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
        {:ok, :reused} -> {:error, "invalid_grant"}
        result -> result
      end
    else
      _ -> {:error, "invalid_grant"}
    end
  end

  def verify_access_token(token, app_id) when is_binary(token) and is_binary(app_id) do
    with {:ok, %{"grant" => grant_id, "app" => ^app_id, "exp" => expires_at}} <-
           Phoenix.Token.verify(BackendWeb.Endpoint, "app access", token, max_age: @access_max_age),
         {:ok, access} <- verify_grant(grant_id, app_id) do
      {:ok, Map.put(access, :expires_at, expires_at)}
    else
      _ -> {:error, :invalid_token}
    end
  end

  def verify_access_token(_token, _app_id), do: {:error, :invalid_token}

  def verify_grant(grant_id, app_id) do
    with %OAuthGrant{revoked_at: nil, app_block_id: ^app_id} = grant <-
           Repo.get(OAuthGrant, grant_id),
         %Block{type: :app, alive: true} = app_block <- Repo.get(Block, app_id),
         %WorkspaceUser{status: "active"} = user <-
           Repo.get_by(WorkspaceUser, id: grant.user_id, workspace_id: grant.workspace_id),
         true <- Authz.with_fresh_cache(fn -> Authz.can?(user, :view, app_block) end) do
      touch_grant(grant)
      {:ok, %{grant: grant, user: user, app_block: app_block}}
    else
      _ -> {:error, :invalid_token}
    end
  end

  def revoke_token(token) when is_binary(token) do
    grant =
      case Repo.get_by(OAuthRefreshToken, token_hash: hash(token)) do
        %OAuthRefreshToken{grant_id: id} ->
          Repo.get(OAuthGrant, id)

        nil ->
          case Phoenix.Token.verify(BackendWeb.Endpoint, "app access", token,
                 max_age: @access_max_age
               ) do
            {:ok, %{"grant" => grant_id}} -> Repo.get(OAuthGrant, grant_id)
            _ -> nil
          end
      end

    if grant, do: revoke_row!(grant)
    :ok
  end

  def revoke_token(_token), do: :ok

  ## Helpers

  defp issue_tokens!(grant, parent_id, changes) do
    refresh_token = random_token()
    now = DateTime.utc_now()

    Repo.insert!(%OAuthRefreshToken{
      grant_id: grant.id,
      parent_id: parent_id,
      token_hash: hash(refresh_token)
    })

    Repo.delete_all(
      from t in OAuthRefreshToken,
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
        Phoenix.Token.sign(BackendWeb.Endpoint, "app access", %{
          "grant" => grant.id,
          "app" => grant.app_block_id,
          "exp" => expires_at
        }),
      token_type: "Bearer",
      expires_in: @access_max_age,
      refresh_token: refresh_token,
      app_id: grant.app_block_id
    }
  end

  defp touch_grant(%OAuthGrant{id: id, last_used_at: last_used_at}) do
    now = DateTime.utc_now()

    if is_nil(last_used_at) or DateTime.diff(now, last_used_at, :second) >= 60 do
      Repo.update_all(from(g in OAuthGrant, where: g.id == ^id), set: [last_used_at: now])
    end
  end

  defp unused_child(token),
    do:
      Repo.one(
        from t in OAuthRefreshToken, where: t.parent_id == ^token.id and is_nil(t.used_at)
      )

  defp spend!(token),
    do: token |> Ecto.Changeset.change(used_at: DateTime.utc_now()) |> Repo.update!()

  defp revoke_row!(grant),
    do: grant |> Ecto.Changeset.change(revoked_at: DateTime.utc_now()) |> Repo.update!()

  defp normalize_name!(raw) do
    name = raw |> to_string() |> String.trim()
    if name == "", do: raise(ArgumentError, "OAuth client name is required")
    String.slice(name, 0, 120)
  end

  defp normalize_redirect_uris!(uris) when is_list(uris) do
    cleaned =
      uris
      |> Enum.map(&(&1 |> to_string() |> String.trim()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    cond do
      cleaned == [] ->
        raise ArgumentError, "At least one redirect URI is required"

      length(cleaned) > @max_redirect_uris ->
        raise ArgumentError, "At most #{@max_redirect_uris} redirect URIs are allowed"

      not Enum.all?(cleaned, &allowed_redirect?/1) ->
        raise ArgumentError, "Redirect URIs must use https or a loopback http address (no #fragment)"

      true ->
        cleaned
    end
  end

  defp normalize_redirect_uris!(_),
    do: raise(ArgumentError, "redirectUris must be a list of URIs")

  defp allowed_redirect?(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{scheme: "https", host: host, fragment: nil} when is_binary(host) and host != "" -> true
      %URI{scheme: "http", host: host, fragment: nil} -> loopback?(host)
      _ -> false
    end
  end

  defp allowed_redirect?(_), do: false

  defp loopback?(host), do: host in ["127.0.0.1", "localhost", "::1", "[::1]"]
  defp without_port(%URI{} = uri), do: {uri.scheme, uri.host, uri.path, uri.query}

  defp any_uri_matches_origin?(uri_lists, normalized_origin) do
    Enum.any?(uri_lists, fn uris ->
      Enum.any?(uris || [], &(origin_of_uri(&1) == {:ok, normalized_origin}))
    end)
  end

  defp normalize_origin(origin) when is_binary(origin) do
    case URI.parse(origin) do
      %URI{scheme: scheme, host: host, path: path, query: nil, fragment: nil, userinfo: nil} =
          uri
      when scheme in ["http", "https"] and is_binary(host) and host != "" and path in [nil, ""] ->
        origin_of_uri(uri)

      _ ->
        :error
    end
  end

  defp origin_of_uri(uri) when is_binary(uri), do: uri |> URI.parse() |> origin_of_uri()

  defp origin_of_uri(%URI{scheme: scheme, host: host, port: port})
       when scheme in ["http", "https"] and is_binary(host) and host != "" do
    scheme = String.downcase(scheme)
    host = host |> String.downcase() |> String.trim_leading("[") |> String.trim_trailing("]")
    formatted_host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    default_port = if scheme == "https", do: 443, else: 80

    origin =
      if is_nil(port) or port == default_port do
        "#{scheme}://#{formatted_host}"
      else
        "#{scheme}://#{formatted_host}:#{port}"
      end

    {:ok, origin}
  end

  defp origin_of_uri(_), do: :error

  defp pkce_valid?(verifier, challenge) when is_binary(verifier) and is_binary(challenge) do
    Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false) == challenge
  end

  defp pkce_valid?(_, _), do: false

  defp random_token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  defp hash(token), do: :crypto.hash(:sha256, token)
end
