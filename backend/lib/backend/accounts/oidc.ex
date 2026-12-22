defmodule Backend.Accounts.OIDC do
  import Ecto.Query

  alias Assent.Strategy.OIDC, as: Strategy

  alias Backend.Accounts.{
    AuthenticationPolicy,
    AuthIdentity,
    AuthUrls,
    FederatedLogin,
    OidcConnection,
    OidcGroupMapping,
    OidcHttp,
    SecretBox,
    WorkspaceSession
  }

  alias Backend.Permissions.{Group, GroupMembership}
  alias Backend.{Events, PageSync, Realtime, Repo}

  def list_active(workspace_id) do
    Repo.all(
      from connection in OidcConnection,
        where: connection.workspace_id == ^workspace_id and connection.status == "active",
        order_by: [asc: connection.name]
    )
  end

  def list(workspace_id) do
    Repo.all(
      from connection in OidcConnection,
        where: connection.workspace_id == ^workspace_id,
        order_by: [asc: connection.name]
    )
  end

  def linked_user_counts(workspace_id) do
    Repo.all(
      from identity in AuthIdentity,
        where:
          identity.workspace_id == ^workspace_id and identity.type == "oidc" and
            not is_nil(identity.connection_id),
        group_by: identity.connection_id,
        select: {identity.connection_id, count(identity.workspace_user_id, :distinct)}
    )
    |> Map.new()
  end

  def get_active!(workspace_id, id) do
    Repo.get_by!(OidcConnection, id: id, workspace_id: workspace_id, status: "active")
  end

  def get_active_by_id!(id), do: Repo.get_by!(OidcConnection, id: id, status: "active")

  def get!(workspace_id, id), do: Repo.get_by!(OidcConnection, id: id, workspace_id: workspace_id)

  def create(workspace, attrs) do
    %OidcConnection{workspace_id: workspace.id}
    |> OidcConnection.changeset(%{
      name: value(attrs, :name),
      status: "draft",
      jit_provisioning: value(attrs, :jit_provisioning) || false,
      sync_profile_on_login: fallback(value(attrs, :sync_profile_on_login), true),
      issuer: value(attrs, :issuer),
      client_id: value(attrs, :client_id),
      encrypted_client_secret: encrypt_required_secret(attrs),
      scopes: scopes(attrs),
      claim_mappings: map_value(attrs, :claim_mappings, %{}),
      auth_params: map_value(attrs, :auth_params, %{}),
      rp_initiated_logout: value(attrs, :rp_initiated_logout) == true,
      end_session_endpoint: value(attrs, :end_session_endpoint)
    })
    |> Repo.insert()
  end

  def update(%OidcConnection{} = connection, attrs) do
    result =
      Repo.transaction(fn ->
        next_issuer = value(attrs, :issuer) || connection.issuer
        next_client_id = value(attrs, :client_id) || connection.client_id
        next_secret = encrypt_optional_secret(attrs) || connection.encrypted_client_secret
        next_scopes = scopes(attrs, connection.scopes)
        next_claim_mappings = map_value(attrs, :claim_mappings, connection.claim_mappings || %{})
        next_auth_params = map_value(attrs, :auth_params, connection.auth_params || %{})

        next_rp_logout =
          fallback(value(attrs, :rp_initiated_logout), connection.rp_initiated_logout)

        next_end_session =
          if has_key?(attrs, :end_session_endpoint),
            do: value(attrs, :end_session_endpoint),
            else: connection.end_session_endpoint

        provider_changed =
          next_issuer != connection.issuer or next_client_id != connection.client_id or
            next_secret != connection.encrypted_client_secret or
            next_scopes != connection.scopes

        subject_namespace_changed =
          next_issuer != connection.issuer or next_client_id != connection.client_id

        if provider_changed and connection.status == "active" do
          case AuthenticationPolicy.ensure_connection_can_be_disabled(connection) do
            :ok -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end
        end

        revoked_token_hashes =
          if provider_changed,
            do: revoke_connection_sessions(connection.id),
            else: []

        if subject_namespace_changed,
          do:
            AuthIdentity
            |> where([identity], identity.connection_id == ^connection.id)
            |> Repo.delete_all()

        updated =
          connection
          |> OidcConnection.changeset(%{
            name: value(attrs, :name) || connection.name,
            status: if(provider_changed, do: "draft", else: connection.status),
            jit_provisioning:
              fallback(value(attrs, :jit_provisioning), connection.jit_provisioning),
            sync_profile_on_login:
              fallback(value(attrs, :sync_profile_on_login), connection.sync_profile_on_login),
            issuer: next_issuer,
            client_id: next_client_id,
            encrypted_client_secret: next_secret,
            scopes: next_scopes,
            claim_mappings: next_claim_mappings,
            auth_params: next_auth_params,
            rp_initiated_logout: next_rp_logout,
            end_session_endpoint: next_end_session,
            last_tested_at: if(provider_changed, do: nil, else: connection.last_tested_at),
            last_test_error: if(provider_changed, do: nil, else: connection.last_test_error),
            last_tested_by_id: if(provider_changed, do: nil, else: connection.last_tested_by_id)
          })
          |> update_or_rollback()

        {updated, revoked_token_hashes}
      end)

    case result do
      {:ok, {updated, token_hashes}} ->
        Realtime.disconnect_session_token_hashes(token_hashes)
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def activate(%OidcConnection{} = connection) do
    with :ok <- require_successful_test(connection),
         :ok <- validate_configuration(connection),
         {:ok, _authorization} <- authorize_url(connection, AuthUrls.oidc_callback(connection.id)) do
      connection
      |> OidcConnection.changeset(%{status: "active"})
      |> Repo.update()
    end
  end

  def validate_configuration(%OidcConnection{} = connection) do
    connection
    |> OidcConnection.changeset(%{}, require_configuration: true)
    |> Ecto.Changeset.apply_action(:validate)
    |> case do
      {:ok, _validated} -> :ok
      {:error, changeset} -> {:error, changeset}
    end
  end

  def disable(%OidcConnection{} = connection) do
    result =
      Repo.transaction(fn ->
        case AuthenticationPolicy.ensure_connection_can_be_disabled(connection) do
          :ok -> :ok
          {:error, reason} -> Repo.rollback(reason)
        end

        token_hashes = revoke_connection_sessions(connection.id)

        updated =
          connection
          |> OidcConnection.changeset(%{status: "disabled"})
          |> update_or_rollback()

        {updated, token_hashes}
      end)

    case result do
      {:ok, {updated, token_hashes}} ->
        Realtime.disconnect_session_token_hashes(token_hashes)
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def delete(%OidcConnection{} = connection) do
    result =
      Repo.transaction(fn ->
        case AuthenticationPolicy.ensure_connection_can_be_disabled(connection) do
          :ok -> :ok
          {:error, reason} -> Repo.rollback(reason)
        end

        token_hashes = revoke_connection_sessions(connection.id)
        deleted = Repo.delete!(connection)
        {deleted, token_hashes}
      end)

    case result do
      {:ok, {deleted, token_hashes}} ->
        Realtime.disconnect_session_token_hashes(token_hashes)
        {:ok, deleted}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def authorize_url(connection, redirect_uri) do
    connection
    |> strategy_config(redirect_uri)
    |> strategy().authorize_url()
  end

  def callback(connection, redirect_uri, params, session_params) do
    with {:ok, result} <-
           connection
           |> strategy_config(redirect_uri)
           |> Keyword.put(:session_params, session_params)
           |> strategy().callback(params),
         :ok <- verify_max_age(connection, result) do
      {:ok, result}
    end
  end

  defp verify_max_age(%OidcConnection{auth_params: %{"max_age" => raw_max_age}}, result)
       when is_binary(raw_max_age) and raw_max_age != "" do
    case Integer.parse(raw_max_age) do
      {max_age, ""} when max_age >= 0 ->
        auth_time = extract_auth_time(result)
        now = System.os_time(:second)

        if is_integer(auth_time) and now - auth_time <= max_age + 60 do
          :ok
        else
          {:error, :auth_time_expired}
        end

      _ ->
        :ok
    end
  end

  defp verify_max_age(_connection, _result), do: :ok

  defp extract_auth_time(result) do
    case get_in(result, [:user, "auth_time"]) do
      ts when is_integer(ts) ->
        ts

      _ ->
        with id_token when is_binary(id_token) <- extract_raw_id_token(result),
             [_, payload_b64, _] <- String.split(id_token, "."),
             {:ok, json} <- Base.url_decode64(payload_b64, padding: false),
             {:ok, %{"auth_time" => ts}} when is_integer(ts) <- Jason.decode(json) do
          ts
        else
          _ -> nil
        end
    end
  end

  defp extract_raw_id_token(%{token: %{"id_token" => id_token}}) when is_binary(id_token),
    do: id_token

  defp extract_raw_id_token(%{token: %{id_token: id_token}}) when is_binary(id_token),
    do: id_token

  defp extract_raw_id_token(_), do: nil

  def finish_login(%OidcConnection{} = connection, claims, opts \\ []) do
    with {:ok, subject} <- required_claim(claims, "sub"),
         {:ok, email} <- optional_verified_email(connection, claims) do
      FederatedLogin.finish(
        connection,
        subject,
        %{
          email: email,
          name: nonempty(get_claim(claims, claim_key(connection, "name"))),
          avatar: nonempty(get_claim(claims, claim_key(connection, "picture"))),
          groups: extract_groups(connection, claims)
        },
        opts
      )
    end
  end

  def validate_login_claims(%OidcConnection{} = connection, claims) do
    with {:ok, _subject} <- required_claim(claims, "sub"),
         {:ok, email} <- optional_verified_email(connection, claims),
         :ok <- require_test_email(connection, email) do
      :ok
    end
  end

  @backchannel_logout_event "http://schemas.openid.net/event/backchannel-logout"

  def backchannel_logout(%OidcConnection{} = connection, logout_token, opts \\ [])
      when is_binary(logout_token) do
    with {:ok, claims} <- verify_logout_token(connection, logout_token, opts) do
      revoke_backchannel_sessions(connection, nonempty(claims["sub"]), nonempty(claims["sid"]))
    end
  end

  def verify_logout_token(%OidcConnection{} = connection, logout_token, opts \\ [])
      when is_binary(logout_token) do
    case Keyword.get(opts, :verifier) ||
           Application.get_env(:backend, :oidc_logout_token_verifier) do
      verifier when is_function(verifier, 2) ->
        with {:ok, claims} <- verifier.(connection, logout_token),
             :ok <- validate_logout_claims(connection, claims, connection.issuer) do
          {:ok, claims}
        end

      _ ->
        with {:ok, header} <- peek_jwt_header(logout_token),
             :ok <- validate_logout_alg(header),
             {:ok, openid_config} <- fetch_openid_config_for_logout(connection, opts),
             {:ok, key_or_secret} <-
               resolve_logout_signing_key(header, openid_config, connection, opts),
             {:ok, %{verified?: true, claims: claims}} <-
               Assent.Strategy.verify_jwt(logout_token, key_or_secret, []),
             expected_issuer <- nonempty(openid_config["issuer"]) || connection.issuer,
             :ok <- validate_logout_claims(connection, claims, expected_issuer) do
          {:ok, claims}
        else
          {:ok, %{verified?: false}} -> {:error, :invalid_signature}
          {:error, reason} -> {:error, reason}
          _ -> {:error, :invalid_logout_token}
        end
    end
  end

  defp validate_logout_alg(%{"alg" => alg}) when is_binary(alg) and alg != "" and alg != "none",
    do: :ok

  defp validate_logout_alg(_), do: {:error, :invalid_alg}

  defp peek_jwt_header(token) do
    with [header_b64, _, _] <- String.split(token, "."),
         {:ok, json} <- Base.url_decode64(header_b64, padding: false),
         {:ok, %{} = header} <- Jason.decode(json) do
      {:ok, header}
    else
      _ -> {:error, :malformed_jwt}
    end
  end

  defp fetch_openid_config_for_logout(connection, opts) do
    case Keyword.get(opts, :openid_config) do
      %{} = cfg ->
        {:ok, cfg}

      _ ->
        url =
          String.trim_trailing(connection.issuer || "", "/") <>
            "/.well-known/openid-configuration"

        OidcHttp.get_json(url)
    end
  end

  defp resolve_logout_signing_key(%{"alg" => "HS" <> _}, _openid_config, connection, _opts) do
    SecretBox.decrypt(connection.encrypted_client_secret)
  end

  defp resolve_logout_signing_key(header, openid_config, _connection, opts) do
    keys_result =
      case Keyword.get(opts, :jwks) do
        %{"keys" => keys} when is_list(keys) ->
          {:ok, keys}

        _ ->
          with jwks_uri when is_binary(jwks_uri) <- nonempty(openid_config["jwks_uri"]),
               {:ok, %{"keys" => keys}} when is_list(keys) <- OidcHttp.get_json(jwks_uri) do
            {:ok, keys}
          else
            _ -> {:error, :jwks_unavailable}
          end
      end

    with {:ok, keys} <- keys_result do
      case header do
        %{"kid" => kid} ->
          case Enum.find(keys, &(&1["kid"] == kid)) do
            %{} = key -> {:ok, key}
            nil -> {:error, :unknown_kid}
          end

        _ ->
          case keys do
            [key] -> {:ok, key}
            _ -> {:error, :missing_kid}
          end
      end
    end
  end

  defp validate_logout_claims(connection, claims, expected_issuer) when is_map(claims) do
    now = System.os_time(:second)
    iss = claims["iss"]
    aud = claims["aud"]
    iat = claims["iat"]
    exp = claims["exp"]
    jti = claims["jti"]
    events = claims["events"]
    sub = nonempty(claims["sub"])
    sid = nonempty(claims["sid"])

    aud_ok? =
      cond do
        is_binary(aud) -> aud == connection.client_id
        is_list(aud) -> connection.client_id in aud
        true -> false
      end

    events_ok? =
      is_map(events) and is_map(Map.get(events, @backchannel_logout_event))

    exp_ok? = is_nil(exp) or (is_integer(exp) and now <= exp + 60)
    iat_ok? = is_integer(iat) and iat <= now + 60

    cond do
      Map.has_key?(claims, "nonce") -> {:error, :nonce_forbidden}
      not is_binary(iss) or iss != expected_issuer -> {:error, :invalid_issuer}
      not aud_ok? -> {:error, :invalid_audience}
      not iat_ok? -> {:error, :invalid_iat}
      not exp_ok? -> {:error, :token_expired}
      is_nil(nonempty(jti)) -> {:error, :missing_jti}
      not events_ok? -> {:error, :missing_logout_event}
      is_nil(sub) and is_nil(sid) -> {:error, :missing_sub_or_sid}
      true -> :ok
    end
  end

  defp validate_logout_claims(_connection, _claims, _issuer), do: {:error, :invalid_claims}

  defp revoke_backchannel_sessions(connection, sub, sid) do
    {count, token_hashes} =
      cond do
        is_binary(sub) ->
          case Repo.get_by(AuthIdentity,
                 workspace_id: connection.workspace_id,
                 type: "oidc",
                 connection_id: connection.id,
                 external_subject: sub
               ) do
            nil ->
              {0, []}

            %AuthIdentity{id: identity_id} ->
              query =
                WorkspaceSession
                |> where([s], s.auth_identity_id == ^identity_id)

              query =
                if is_binary(sid),
                  do: where(query, [s], s.oidc_sid == ^sid),
                  else: query

              query
              |> select([s], s.token)
              |> Repo.delete_all()
          end

        is_binary(sid) ->
          identity_ids =
            from(i in AuthIdentity,
              where:
                i.workspace_id == ^connection.workspace_id and i.connection_id == ^connection.id,
              select: i.id
            )

          WorkspaceSession
          |> where([s], s.auth_identity_id in subquery(identity_ids) and s.oidc_sid == ^sid)
          |> select([s], s.token)
          |> Repo.delete_all()

        true ->
          {0, []}
      end

    Realtime.disconnect_session_token_hashes(token_hashes)
    {:ok, count}
  end

  def logout_url(%WorkspaceSession{
        encrypted_id_token: encrypted_id_token,
        auth_identity: %AuthIdentity{
          type: "oidc",
          connection: %OidcConnection{rp_initiated_logout: true} = connection
        }
      }) do
    with endpoint when is_binary(endpoint) <- resolve_end_session_endpoint(connection),
         true <- OidcConnection.safe_endpoint_url?(endpoint, allow_query: true) do
      id_token =
        case encrypted_id_token do
          binary when is_binary(binary) ->
            case SecretBox.decrypt(binary) do
              {:ok, token} -> token
              _ -> nil
            end

          _ ->
            nil
        end

      post_logout_redirect =
        case Application.get_env(:backend, :frontend_url) do
          url when is_binary(url) ->
            case URI.parse(url) do
              %URI{scheme: scheme, host: host}
              when scheme in ["http", "https"] and is_binary(host) and host != "" ->
                url

              _ ->
                nil
            end

          _ ->
            nil
        end

      query_params =
        [{"client_id", connection.client_id}]
        |> maybe_append_param("id_token_hint", id_token)
        |> maybe_append_param("post_logout_redirect_uri", post_logout_redirect)

      uri = URI.parse(endpoint)

      existing_query =
        if is_binary(uri.query), do: URI.decode_query(uri.query) |> Map.to_list(), else: []

      %{uri | query: URI.encode_query(existing_query ++ query_params)} |> URI.to_string()
    else
      _ -> nil
    end
  end

  def logout_url(_session), do: nil

  def list_group_mappings(connection_id) do
    Repo.all(
      from mapping in OidcGroupMapping,
        where: mapping.connection_id == ^connection_id,
        join: group in assoc(mapping, :group),
        preload: [group: group],
        order_by: [asc: fragment("lower(?)", mapping.external_group), asc: group.name]
    )
  end

  def list_workspace_group_mappings(workspace_id) do
    Repo.all(
      from mapping in OidcGroupMapping,
        where: mapping.workspace_id == ^workspace_id,
        join: group in assoc(mapping, :group),
        preload: [group: group],
        order_by: [asc: fragment("lower(?)", mapping.external_group), asc: group.name]
    )
    |> Enum.group_by(& &1.connection_id)
  end

  def create_group_mapping(%OidcConnection{} = connection, attrs) do
    group_id = value(attrs, :group_id)

    with {:ok, uuid} <- cast_uuid(group_id),
         %Group{} = group <-
           Repo.get_by(Group, id: uuid, workspace_id: connection.workspace_id) do
      %OidcGroupMapping{
        workspace_id: connection.workspace_id,
        connection_id: connection.id
      }
      |> OidcGroupMapping.changeset(%{
        external_group: value(attrs, :external_group),
        group_id: group.id
      })
      |> Repo.insert()
      |> case do
        {:ok, mapping} -> {:ok, %{mapping | group: group}}
        {:error, changeset} -> {:error, changeset}
      end
    else
      _ -> {:error, :group_not_found}
    end
  end

  def delete_group_mapping(%OidcConnection{} = connection, mapping_id) do
    with {:ok, uuid} <- cast_uuid(mapping_id),
         %OidcGroupMapping{} = mapping <-
           Repo.get_by(OidcGroupMapping, id: uuid, connection_id: connection.id) do
      Events.transaction(fn ->
        Repo.delete!(mapping)

        still_mapped? =
          Repo.exists?(
            from m in OidcGroupMapping,
              where: m.connection_id == ^connection.id and m.group_id == ^mapping.group_id
          )

        affected_user_ids =
          if still_mapped? do
            []
          else
            {_count, user_ids} =
              GroupMembership
              |> where(
                [gm],
                gm.group_id == ^mapping.group_id and gm.managed_by_connection_id == ^connection.id
              )
              |> select([gm], gm.user_id)
              |> Repo.delete_all()

            user_ids
          end

        if affected_user_ids != [] do
          PageSync.reset_users!(connection.workspace_id, Enum.uniq(affected_user_ids), [])
        end

        :ok
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  def preview_group_mappings(%OidcConnection{} = connection, raw_groups) do
    external_groups =
      raw_groups
      |> normalize_group_list()
      |> Enum.uniq()

    mappings = list_group_mappings(connection.id)
    group_set = MapSet.new(external_groups)

    matched_mappings =
      Enum.filter(mappings, &MapSet.member?(group_set, &1.external_group))

    matched_external = MapSet.new(matched_mappings, & &1.external_group)
    unmatched_external = Enum.reject(external_groups, &MapSet.member?(matched_external, &1))

    matched_groups =
      matched_mappings
      |> Enum.uniq_by(& &1.group_id)
      |> Enum.map(fn mapping ->
        %{
          groupId: mapping.group_id,
          groupName: mapping.group.name,
          matchedBy:
            matched_mappings
            |> Enum.filter(&(&1.group_id == mapping.group_id))
            |> Enum.map(& &1.external_group)
        }
      end)

    %{
      groupClaim: claim_key(connection, "groups"),
      inputGroups: external_groups,
      matchedGroups: matched_groups,
      unmatchedExternalGroups: unmatched_external
    }
  end

  def serialize_group_mapping(%OidcGroupMapping{} = mapping) do
    group = if Ecto.assoc_loaded?(mapping.group), do: mapping.group, else: nil

    %{
      id: mapping.id,
      externalGroup: mapping.external_group,
      groupId: mapping.group_id,
      groupName: if(group, do: group.name, else: nil)
    }
  end

  def serialize(connection) do
    %{
      id: connection.id,
      name: connection.name,
      status: connection.status,
      jitProvisioning: connection.jit_provisioning,
      syncProfileOnLogin: connection.sync_profile_on_login != false,
      issuer: connection.issuer || "",
      clientId: connection.client_id || "",
      scopes: connection.scopes,
      claimMappings: connection.claim_mappings || %{},
      authParams: connection.auth_params || %{},
      rpInitiatedLogout: connection.rp_initiated_logout == true,
      endSessionEndpoint: connection.end_session_endpoint || "",
      hasClientSecret: not is_nil(connection.encrypted_client_secret),
      lastTestedAt: connection.last_tested_at,
      lastTestError: connection.last_test_error
    }
  end

  defp strategy_config(connection, redirect_uri) do
    {:ok, client_secret} = SecretBox.decrypt(connection.encrypted_client_secret)

    scopes =
      connection.scopes
      |> Enum.reject(&(&1 == "openid"))
      |> Enum.join(" ")

    auth_params =
      [scope: scopes]
      |> maybe_put_auth_param(:prompt, connection.auth_params)
      |> maybe_put_auth_param(:max_age, connection.auth_params)
      |> maybe_put_auth_param(:acr_values, connection.auth_params)

    [
      base_url: connection.issuer,
      client_id: connection.client_id,
      client_secret: client_secret,
      redirect_uri: redirect_uri,
      authorization_params: auth_params,
      code_verifier: true,
      nonce: random_nonce(),
      http_adapter: OidcHttp
    ]
  end

  defp maybe_put_auth_param(params, key, auth_params) when is_map(auth_params) do
    case nonempty(Map.get(auth_params, Atom.to_string(key))) do
      nil -> params
      val -> Keyword.put(params, key, val)
    end
  end

  defp maybe_put_auth_param(params, _key, _auth_params), do: params

  defp resolve_end_session_endpoint(%OidcConnection{end_session_endpoint: url})
       when is_binary(url) and url != "",
       do: url

  defp resolve_end_session_endpoint(%OidcConnection{issuer: issuer})
       when is_binary(issuer) and issuer != "" do
    discovery_url = String.trim_trailing(issuer, "/") <> "/.well-known/openid-configuration"

    case OidcHttp.get_json(discovery_url) do
      {:ok, %{"end_session_endpoint" => endpoint}} when is_binary(endpoint) ->
        nonempty(endpoint)

      _ ->
        nil
    end
  end

  defp resolve_end_session_endpoint(_), do: nil

  defp maybe_append_param(params, _key, nil), do: params
  defp maybe_append_param(params, _key, ""), do: params
  defp maybe_append_param(params, key, val), do: params ++ [{key, val}]

  defp claim_key(%OidcConnection{claim_mappings: mappings}, default_key) when is_map(mappings) do
    nonempty(Map.get(mappings, default_key)) || default_key
  end

  defp claim_key(_connection, default_key), do: default_key

  defp get_claim(claims, key) when is_map(claims) and is_binary(key) do
    case Map.fetch(claims, key) do
      {:ok, val} ->
        val

      :error ->
        if String.contains?(key, ".") do
          key
          |> String.split(".")
          |> Enum.reduce_while(claims, fn
            part, %{} = current ->
              case Map.fetch(current, part) do
                {:ok, next} -> {:cont, next}
                :error -> {:halt, nil}
              end

            _part, _other ->
              {:halt, nil}
          end)
        else
          nil
        end
    end
  end

  defp get_claim(_claims, _key), do: nil

  defp has_claim?(claims, key) when is_map(claims) and is_binary(key) do
    cond do
      Map.has_key?(claims, key) ->
        true

      String.contains?(key, ".") ->
        key
        |> String.split(".")
        |> Enum.reduce_while({true, claims}, fn
          part, {true, %{} = current} ->
            if Map.has_key?(current, part),
              do: {:cont, {true, Map.get(current, part)}},
              else: {:halt, {false, nil}}

          _part, _ ->
            {:halt, {false, nil}}
        end)
        |> elem(0)

      true ->
        false
    end
  end

  defp has_claim?(_claims, _key), do: false

  defp extract_groups(connection, claims) do
    key = claim_key(connection, "groups")

    if has_claim?(claims, key) do
      claims
      |> get_claim(key)
      |> normalize_group_list()
    else
      :missing
    end
  end

  defp normalize_group_list(list) when is_list(list) do
    list
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_group_list(str) when is_binary(str) do
    str
    |> String.split(~r/[\s,]+/, trim: true)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_group_list(_), do: []

  defp random_nonce do
    32
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  defp strategy, do: Application.get_env(:backend, :oidc_strategy, Strategy)

  defp require_successful_test(%OidcConnection{
         last_tested_at: %DateTime{},
         last_test_error: nil
       }),
       do: :ok

  defp require_successful_test(_connection), do: {:error, :connection_test_required}

  defp require_test_email(%OidcConnection{jit_provisioning: true}, nil),
    do: {:error, {:missing_claim, "email"}}

  defp require_test_email(_connection, _email), do: :ok

  defp revoke_connection_sessions(connection_id) do
    identity_ids =
      from(identity in AuthIdentity,
        where: identity.connection_id == ^connection_id,
        select: identity.id
      )

    {_count, token_hashes} =
      WorkspaceSession
      |> where([session], session.auth_identity_id in subquery(identity_ids))
      |> select([session], session.token)
      |> Repo.delete_all()

    token_hashes
  end

  defp verified_email(connection, claims) do
    email_key = claim_key(connection, "email")
    verified_key = claim_key(connection, "email_verified")

    with {:ok, email} <- required_claim(claims, email_key),
         true <-
           get_claim(claims, verified_key) in [true, "true"] || {:error, :email_not_verified} do
      {:ok, String.downcase(email)}
    end
  end

  defp optional_verified_email(connection, claims) do
    email_key = claim_key(connection, "email")

    if nonempty(get_claim(claims, email_key)),
      do: verified_email(connection, claims),
      else: {:ok, nil}
  end

  defp required_claim(claims, key) do
    case nonempty(get_claim(claims, key)) do
      nil -> {:error, {:missing_claim, key}}
      value -> {:ok, value}
    end
  end

  defp map_value(attrs, key, default) do
    case value(attrs, key) do
      map when is_map(map) -> map
      _ -> default
    end
  end

  defp has_key?(attrs, key) do
    string_key = Atom.to_string(key)
    camel_key = Regex.replace(~r/_([a-z])/, string_key, fn _, letter -> String.upcase(letter) end)

    Map.has_key?(attrs, string_key) or Map.has_key?(attrs, camel_key) or
      Map.has_key?(attrs, key) or Map.has_key?(attrs, camel_atom(key))
  end

  defp cast_uuid(value) when is_binary(value), do: Ecto.UUID.cast(value)
  defp cast_uuid(_), do: :error

  defp nonempty(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp nonempty(_value), do: nil

  defp scopes(attrs, fallback \\ ["openid", "email", "profile"]) do
    case value(attrs, :scopes) do
      values when is_list(values) -> values
      value when is_binary(value) -> String.split(value, ~r/[\s,]+/, trim: true)
      _ -> fallback
    end
  end

  defp encrypt_required_secret(attrs) do
    case nonempty(value(attrs, :client_secret)) do
      nil -> nil
      secret -> SecretBox.encrypt(secret)
    end
  end

  defp encrypt_optional_secret(attrs), do: encrypt_required_secret(attrs)
  defp fallback(nil, old), do: old
  defp fallback(value, _old), do: value

  defp update_or_rollback(changeset) do
    case Repo.update(changeset) do
      {:ok, record} -> record
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp value(attrs, key) do
    string_key = Atom.to_string(key)
    camel_key = Regex.replace(~r/_([a-z])/, string_key, fn _, letter -> String.upcase(letter) end)

    Map.get(
      attrs,
      string_key,
      Map.get(attrs, camel_key, Map.get(attrs, key, Map.get(attrs, camel_atom(key))))
    )
  end

  defp camel_atom(:client_id), do: :clientId
  defp camel_atom(:client_secret), do: :clientSecret
  defp camel_atom(:jit_provisioning), do: :jitProvisioning
  defp camel_atom(:sync_profile_on_login), do: :syncProfileOnLogin
  defp camel_atom(:claim_mappings), do: :claimMappings
  defp camel_atom(:auth_params), do: :authParams
  defp camel_atom(:rp_initiated_logout), do: :rpInitiatedLogout
  defp camel_atom(:end_session_endpoint), do: :endSessionEndpoint
  defp camel_atom(:external_group), do: :externalGroup
  defp camel_atom(:group_id), do: :groupId
  defp camel_atom(key), do: key
end
