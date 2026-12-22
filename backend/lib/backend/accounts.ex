defmodule Backend.Accounts do
  import Ecto.Query

  alias Backend.Accounts.{
    AuthenticationPolicy,
    AuthIdentity,
    OidcConnection,
    PasswordCredential,
    WorkspaceSession,
    WorkspaceUser
  }

  alias Backend.{Permissions, Realtime, Repo, Workspaces}

  @last_seen_touch_interval_seconds 300
  @workspace_registration_lock_id 7_391_824_510_231

  def workspace_registration_mode do
    Application.get_env(:backend, :workspace_registration, :open)
  end

  def workspace_registration_status do
    mode = workspace_registration_mode()
    has_workspace = Repo.exists?(Backend.Workspaces.Workspace)

    registration_allowed =
      case mode do
        :open -> true
        :closed -> false
        :first_only -> not has_workspace
      end

    %{
      mode: mode,
      registration_allowed: registration_allowed,
      setup_required: not has_workspace and registration_allowed
    }
  end

  def register_workspace(attrs, opts \\ []) do
    enforce_policy? = Keyword.get(opts, :enforce_registration_policy, false)

    Repo.transaction(fn ->
      if enforce_policy? do
        enforce_registration_policy!()
      end

      workspace =
        Workspaces.create_workspace!(%{
          name:
            Map.get(
              attrs,
              "workspaceName",
              Map.get(attrs, :workspace_name, "#{value(attrs, :name)}'s Workspace")
            ),
          slug: Map.get(attrs, "workspaceSlug", Map.get(attrs, :workspace_slug))
        })

      now = DateTime.utc_now()

      workspace_user =
        %WorkspaceUser{workspace_id: workspace.id}
        |> WorkspaceUser.registration_changeset(%{
          name: value(attrs, :name),
          email: value(attrs, :email),
          account_type: "owner",
          source: "manual",
          status: "active",
          joined_at: now,
          confirmed_at: now
        })
        |> insert_or_rollback()

      identity =
        %AuthIdentity{workspace_id: workspace.id, workspace_user_id: workspace_user.id}
        |> AuthIdentity.changeset(%{type: "password", external_subject: workspace_user.email})
        |> insert_or_rollback()

      %PasswordCredential{auth_identity_id: identity.id}
      |> PasswordCredential.changeset(%{password: value(attrs, :password)})
      |> insert_or_rollback()

      Permissions.grant_initial_owner!(workspace, workspace_user.id)
      Permissions.ensure_personal_space!(workspace, workspace_user.id)
      Backend.Tasks.seed_default_views!(workspace.id, workspace_user.id)
      root = Backend.Blocks.create_root_page!(workspace, workspace_user)

      {workspace_user, workspace, identity, root}
    end)
  rescue
    error in Ecto.InvalidChangesetError -> {:error, error.changeset}
  end

  def register_workspace_session(attrs, opts \\ []) do
    Repo.transaction(fn ->
      case register_workspace(attrs, opts) do
        {:ok, {workspace_user, workspace, identity, root}} ->
          token = generate_workspace_session(workspace_user, identity.id, opts)
          {workspace_user, workspace, token, root}

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp enforce_registration_policy! do
    case workspace_registration_mode() do
      :open ->
        :ok

      :closed ->
        Repo.rollback(:registration_closed)

      :first_only ->
        Repo.query!("SELECT pg_advisory_xact_lock($1)", [@workspace_registration_lock_id])

        if Repo.exists?(Backend.Workspaces.Workspace) do
          Repo.rollback(:registration_closed)
        else
          :ok
        end
    end
  end

  def register_workspace_user(workspace, attrs) do
    Repo.transaction(fn ->
      now = DateTime.utc_now()

      workspace_user =
        %WorkspaceUser{workspace_id: workspace.id}
        |> WorkspaceUser.registration_changeset(%{
          name: value(attrs, :name),
          email: value(attrs, :email),
          account_type: Map.get(attrs, :account_type, Map.get(attrs, "accountType", "member")),
          source: Map.get(attrs, :source, "manual"),
          status: "active",
          joined_at: now,
          confirmed_at: now
        })
        |> insert_or_rollback()

      identity =
        %AuthIdentity{workspace_id: workspace.id, workspace_user_id: workspace_user.id}
        |> AuthIdentity.changeset(%{type: "password", external_subject: workspace_user.email})
        |> insert_or_rollback()

      %PasswordCredential{auth_identity_id: identity.id}
      |> PasswordCredential.changeset(%{password: value(attrs, :password)})
      |> insert_or_rollback()

      if workspace_user.account_type == "owner",
        do: Permissions.grant_initial_owner!(workspace, workspace_user.id)

      if workspace_user.account_type != "guest",
        do: Permissions.ensure_personal_space!(workspace, workspace_user.id)

      if workspace_user.account_type in ["owner", "member", "guest"],
        do: Backend.Tasks.seed_default_views!(workspace.id, workspace_user.id)

      {workspace_user, identity}
    end)
  end

  def create_workspace_user(workspace, attrs) do
    status = Map.get(attrs, "status", Map.get(attrs, :status, "invited"))

    result =
      %WorkspaceUser{workspace_id: workspace.id, invited_by_id: Map.get(attrs, :invited_by_id)}
      |> WorkspaceUser.registration_changeset(%{
        name: Map.get(attrs, "name", Map.get(attrs, :name, value(attrs, :email))),
        email: value(attrs, :email),
        account_type: Map.get(attrs, "accountType", Map.get(attrs, :account_type, "member")),
        source: Map.get(attrs, :source, if(status == "invited", do: "invite", else: "manual")),
        status: status,
        joined_at: if(status == "active", do: DateTime.utc_now(), else: nil)
      })
      |> Repo.insert()

    case result do
      {:ok, %WorkspaceUser{account_type: type} = user}
      when type in ["owner", "member", "guest"] ->
        Backend.Tasks.seed_default_views!(workspace.id, user.id)
        {:ok, user}

      other ->
        other
    end
  end

  @doc """
  Sets the user's password, adding a password sign-in if they don't have one. Other sign-ins and
  sessions are unchanged.
  """
  def put_password(%WorkspaceUser{} = workspace_user, password) do
    Repo.transaction(fn ->
      identity =
        Repo.get_by(AuthIdentity, workspace_user_id: workspace_user.id, type: "password") ||
          %AuthIdentity{
            workspace_id: workspace_user.workspace_id,
            workspace_user_id: workspace_user.id
          }
          |> AuthIdentity.changeset(%{type: "password", external_subject: workspace_user.email})
          |> insert_or_rollback()

      PasswordCredential
      |> where([credential], credential.auth_identity_id == ^identity.id)
      |> Repo.delete_all()

      %PasswordCredential{auth_identity_id: identity.id}
      |> PasswordCredential.changeset(%{password: password})
      |> insert_or_rollback()

      workspace_user
    end)
  end

  def authenticate(workspace_identifier, email, password)
      when is_binary(workspace_identifier) and is_binary(email) and is_binary(password) do
    normalized_email = String.downcase(email)

    query =
      from identity in AuthIdentity,
        join: workspace_user in assoc(identity, :workspace_user),
        join: workspace in assoc(workspace_user, :workspace),
        join: credential in assoc(identity, :password_credential),
        where:
          identity.type == "password" and identity.external_subject == ^normalized_email and
            (workspace.slug == ^workspace_identifier or
               fragment("?::text", workspace.id) == ^workspace_identifier) and
            workspace_user.status == "active",
        select: {workspace_user, workspace, credential, identity}

    case Repo.one(query) do
      {workspace_user, workspace, credential, identity} ->
        password_valid? = PasswordCredential.valid_password?(credential, password)

        if password_valid? and
             AuthenticationPolicy.password_login_allowed?(workspace, workspace_user),
           do: {Repo.preload(workspace_user, :workspace), identity},
           else: nil

      nil ->
        PasswordCredential.valid_password?(nil, password)
        nil
    end
  end

  def authenticate_session(workspace_identifier, email, password, opts \\ [])
      when is_binary(workspace_identifier) and is_binary(email) and is_binary(password) do
    Repo.transaction(fn ->
      workspace =
        Repo.one(
          from workspace in Backend.Workspaces.Workspace,
            where:
              workspace.slug == ^workspace_identifier or
                fragment("?::text", workspace.id) == ^workspace_identifier,
            lock: "FOR SHARE"
        )

      case workspace && authenticate(workspace.id, email, password) do
        {workspace_user, identity} ->
          {workspace_user, generate_workspace_session(workspace_user, identity.id, opts)}

        nil ->
          Repo.rollback(:invalid_credentials)
      end
    end)
  end

  def get_workspace_user!(id), do: Repo.get!(WorkspaceUser, id) |> Repo.preload(:workspace)

  def get_workspace_user_by_email(workspace_id, email) when is_binary(email) do
    Repo.get_by(WorkspaceUser, workspace_id: workspace_id, email: String.downcase(email))
  end

  def generate_workspace_session(workspace_user, auth_identity_id \\ nil, opts \\ []) do
    {token, session} = WorkspaceSession.build(workspace_user, auth_identity_id, opts)
    Repo.insert!(session)
    token
  end

  def get_workspace_user_by_session_token(token) when is_binary(token) do
    with {:ok, query} <- WorkspaceSession.verify_query(token),
         do: Repo.one(query),
         else: (_ -> nil)
  end

  def get_workspace_user_and_session_by_token(token) when is_binary(token) do
    with {:ok, query} <- WorkspaceSession.verify_with_session_query(token),
         {workspace_user, session} <- Repo.one(query) do
      maybe_touch_session_last_seen(session)
      {workspace_user, session}
    else
      _ -> nil
    end
  end

  def get_workspace_user_and_session_token_hash(token) when is_binary(token) do
    with {:ok, query} <- WorkspaceSession.verify_query(token, true),
         do: Repo.one(query),
         else: (_ -> nil)
  end

  def list_workspace_session_token_hashes(workspace_user_id) do
    Repo.all(
      from session in WorkspaceSession,
        where: session.workspace_user_id == ^workspace_user_id,
        select: session.token
    )
  end

  def list_active_sessions(workspace_user_id) do
    now = DateTime.utc_now()

    Repo.all(
      from session in WorkspaceSession,
        where: session.workspace_user_id == ^workspace_user_id and session.expires_at > ^now,
        left_join: identity in assoc(session, :auth_identity),
        left_join: connection in assoc(identity, :connection),
        preload: [auth_identity: {identity, connection: connection}],
        order_by: [
          desc_nulls_last: session.last_seen_at,
          desc: session.inserted_at
        ]
    )
  end

  def revoke_session_by_id(workspace_user_id, session_id) do
    case Ecto.UUID.cast(session_id) do
      {:ok, uuid} ->
        {count, token_hashes} =
          WorkspaceSession
          |> where([s], s.workspace_user_id == ^workspace_user_id and s.id == ^uuid)
          |> select([s], s.token)
          |> Repo.delete_all()

        if count > 0 do
          Realtime.disconnect_session_token_hashes(token_hashes)
          :ok
        else
          {:error, :not_found}
        end

      :error ->
        {:error, :not_found}
    end
  end

  def revoke_other_sessions(workspace_user_id, current_session_id) do
    revoke_all_user_sessions(workspace_user_id, except_session_id: current_session_id)
  end

  def revoke_all_user_sessions(workspace_user_id, opts \\ []) do
    except_session_id = Keyword.get(opts, :except_session_id)

    query =
      WorkspaceSession
      |> where([s], s.workspace_user_id == ^workspace_user_id)

    query =
      case except_session_id && Ecto.UUID.cast(except_session_id) do
        {:ok, uuid} -> where(query, [s], s.id != ^uuid)
        _ -> query
      end

    {count, token_hashes} =
      query
      |> select([s], s.token)
      |> Repo.delete_all()

    Realtime.disconnect_session_token_hashes(token_hashes)
    {:ok, count}
  end

  def list_auth_identities(workspace_user_id) do
    Repo.all(
      from identity in AuthIdentity,
        where: identity.workspace_user_id == ^workspace_user_id,
        left_join: connection in assoc(identity, :connection),
        preload: [connection: connection],
        order_by: [asc: identity.type, asc: identity.inserted_at]
    )
  end

  def list_workspace_member_auth_methods(workspace_id) do
    Repo.all(
      from identity in AuthIdentity,
        where: identity.workspace_id == ^workspace_id,
        distinct: [identity.workspace_user_id, identity.type],
        select: {identity.workspace_user_id, identity.type}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {user_id, types} -> {user_id, Enum.sort(types)} end)
  end

  def unlink_auth_identity(%WorkspaceUser{} = workspace_user, identity_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(identity_id) do
      result =
        Repo.transaction(fn ->
          locked_user =
            Repo.one!(
              from u in WorkspaceUser,
                where: u.id == ^workspace_user.id,
                lock: "FOR UPDATE"
            )

          identity =
            Repo.one(
              from i in AuthIdentity,
                where:
                  i.id == ^uuid and i.workspace_id == ^locked_user.workspace_id and
                    i.workspace_user_id == ^locked_user.id,
                left_join: c in assoc(i, :connection),
                preload: [connection: c]
            )

          unless identity, do: Repo.rollback(:not_found)

          if identity.type == "password" do
            if locked_user.account_type == "owner" do
              Repo.rollback(:owner_password_required)
            end

            has_active_oidc? =
              Repo.exists?(
                from i in AuthIdentity,
                  join: c in OidcConnection,
                  on: c.id == i.connection_id,
                  where:
                    i.workspace_user_id == ^locked_user.id and i.type == "oidc" and
                      c.status == "active"
              )

            unless has_active_oidc?, do: Repo.rollback(:last_sign_in_method)
          end

          {revoked_count, token_hashes} =
            WorkspaceSession
            |> where([s], s.auth_identity_id == ^identity.id)
            |> select([s], s.token)
            |> Repo.delete_all()

          Repo.delete!(identity)
          {revoked_count, token_hashes}
        end)

      case result do
        {:ok, {revoked_count, token_hashes}} ->
          Realtime.disconnect_session_token_hashes(token_hashes)
          {:ok, revoked_count}

        {:error, reason} ->
          {:error, reason}
      end
    else
      :error -> {:error, :not_found}
    end
  end

  def can_unlink_identity?(%WorkspaceUser{} = user, %AuthIdentity{type: "oidc"}, _identities),
    do: user.account_type not in ["agent", "app"]

  def can_unlink_identity?(
        %WorkspaceUser{account_type: account_type},
        %AuthIdentity{type: "password"},
        identities
      ) do
    account_type not in ["owner", "agent", "app"] and
      Enum.any?(identities, fn candidate ->
        candidate.type == "oidc" and
          match?(%OidcConnection{status: "active"}, candidate.connection)
      end)
  end

  def serialize_session(%WorkspaceSession{} = session, current_session_id \\ nil) do
    {auth_method, connection_name} =
      case session.auth_identity do
        %AuthIdentity{type: "password"} ->
          {"password", nil}

        %AuthIdentity{type: "oidc", connection: %OidcConnection{name: name}} ->
          {"oidc", name}

        %AuthIdentity{type: "oidc"} ->
          {"oidc", nil}

        _ ->
          {"unknown", nil}
      end

    %{
      id: session.id,
      authMethod: auth_method,
      connectionName: connection_name,
      userAgent: session.user_agent,
      createdAt: session.inserted_at,
      lastSeenAt: session.last_seen_at || session.inserted_at,
      expiresAt: session.expires_at,
      current: not is_nil(current_session_id) and session.id == current_session_id
    }
  end

  def serialize_auth_identity(%AuthIdentity{} = identity, can_unlink?) do
    connection =
      if Ecto.assoc_loaded?(identity.connection), do: identity.connection, else: nil

    %{
      id: identity.id,
      type: identity.type,
      connectionId: identity.connection_id,
      connectionName: if(connection, do: connection.name, else: nil),
      connectionStatus: if(connection, do: connection.status, else: nil),
      externalSubject: identity.external_subject,
      createdAt: identity.inserted_at,
      canUnlink: can_unlink?
    }
  end

  def revoke_workspace_sessions(workspace_user_id, _opts \\ []) do
    {_count, _} =
      WorkspaceSession
      |> where([session], session.workspace_user_id == ^workspace_user_id)
      |> Repo.delete_all()

    :ok
  end

  def delete_workspace_session(token) when is_binary(token) do
    with {:ok, hashed_token} <- WorkspaceSession.hash(token) do
      WorkspaceSession |> where([session], session.token == ^hashed_token) |> Repo.delete_all()
      :ok
    else
      :error -> :ok
    end
  end

  def logout_url_for_token(token) when is_binary(token) do
    with {:ok, hashed_token} <- WorkspaceSession.hash(token),
         %WorkspaceSession{} = session <-
           Repo.one(
             from s in WorkspaceSession,
               where: s.token == ^hashed_token,
               left_join: i in assoc(s, :auth_identity),
               left_join: c in assoc(i, :connection),
               preload: [auth_identity: {i, connection: c}]
           ) do
      Backend.Accounts.OIDC.logout_url(session)
    else
      _ -> nil
    end
  end

  def logout_url_for_token(_), do: nil

  defp maybe_touch_session_last_seen(%WorkspaceSession{token: token, last_seen_at: last_seen_at}) do
    now = DateTime.utc_now()
    stale_before = DateTime.add(now, -@last_seen_touch_interval_seconds, :second)

    if is_nil(last_seen_at) or DateTime.compare(last_seen_at, stale_before) == :lt do
      WorkspaceSession
      |> where(
        [s],
        s.token == ^token and (is_nil(s.last_seen_at) or s.last_seen_at < ^stale_before)
      )
      |> Repo.update_all(set: [last_seen_at: now])
    end

    :ok
  end

  defp insert_or_rollback(changeset) do
    case Repo.insert(changeset) do
      {:ok, value} -> value
      {:error, failed_changeset} -> Repo.rollback(failed_changeset)
    end
  end

  defp value(attrs, key), do: Map.get(attrs, Atom.to_string(key), Map.get(attrs, key))
end
