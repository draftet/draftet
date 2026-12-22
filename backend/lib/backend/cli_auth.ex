defmodule Backend.CliAuth do
  @moduledoc """
  User-scoped CLI authentication for `draftet-app` via Device Authorization (RFC 8628).

  Each login produces a revocable `dk_cli_...` token scoped to one `(workspace, workspace_user)`.
  Tokens are stored hashed (SHA-256) and checked against live user status and workspace/resource
  permissions on every request.
  """

  import Ecto.Query

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Authz
  alias Backend.CliAuth.{DeviceCode, Token}
  alias Backend.Repo
  alias Backend.Workspaces.Workspace

  @device_code_ttl_seconds 900
  @poll_interval_seconds 2
  @token_prefix "dk_cli_"
  @user_code_alphabet ~c"ABCDEFGHJKLMNPQRSTUVWXYZ23456789"

  def token_prefix, do: @token_prefix

  @doc "Creates a pending device code pair (`device_code` secret + human-readable `user_code`)."
  def create_device_code(label \\ nil) do
    clean_label = normalize_label(label)
    expires_at = DateTime.add(DateTime.utc_now(), @device_code_ttl_seconds, :second)
    prune_expired_device_codes()

    insert_unique_device_code(clean_label, expires_at, 5)
  end

  defp insert_unique_device_code(_label, _expires_at, 0),
    do: {:error, :code_generation_failed}

  defp insert_unique_device_code(label, expires_at, attempts) do
    raw_device_code = generate_secret(32)
    user_code = generate_user_code()

    attrs = %{
      device_code_hash: hash_token(raw_device_code),
      user_code: user_code,
      label: label,
      status: "pending",
      expires_at: expires_at
    }

    case %DeviceCode{} |> DeviceCode.changeset(attrs) |> Repo.insert() do
      {:ok, record} ->
        {:ok,
         %{
           deviceCode: raw_device_code,
           userCode: record.user_code,
           label: record.label,
           expiresIn: @device_code_ttl_seconds,
           interval: @poll_interval_seconds
         }}

      {:error, _changeset} ->
        insert_unique_device_code(label, expires_at, attempts - 1)
    end
  end

  @doc "Looks up a device code by its human-readable `user_code` for the `/cli/auth` approval page."
  def lookup_device_code(raw_user_code) when is_binary(raw_user_code) do
    case normalize_user_code(raw_user_code) do
      nil ->
        {:error, :not_found}

      code ->
        case Repo.get_by(DeviceCode, user_code: code) do
          nil ->
            {:error, :not_found}

          %DeviceCode{} = record ->
            cond do
              expired?(record) ->
                {:error, :expired}

              record.status != "pending" ->
                {:error, :already_used}

              true ->
                {:ok,
                 %{
                   userCode: record.user_code,
                   label: record.label,
                   status: record.status,
                   expiresAt: record.expires_at
                 }}
            end
        end
    end
  end

  def lookup_device_code(_), do: {:error, :not_found}

  @doc "Approves a pending device code on behalf of the signed-in `WorkspaceUser`."
  def approve_device_code(%WorkspaceUser{status: "active"} = user, raw_user_code)
      when is_binary(raw_user_code) do
    case normalize_user_code(raw_user_code) do
      nil ->
        {:error, :not_found}

      code ->
        now = DateTime.utc_now()

        {count, _} =
          from(d in DeviceCode,
            where:
              d.user_code == ^code and d.status == "pending" and d.expires_at > ^now
          )
          |> Repo.update_all(
            set: [
              status: "approved",
              workspace_id: user.workspace_id,
              workspace_user_id: user.id,
              updated_at: now
            ]
          )

        if count == 1 do
          {:ok, code}
        else
          case Repo.get_by(DeviceCode, user_code: code) do
            nil -> {:error, :not_found}
            record -> if expired?(record), do: {:error, :expired}, else: {:error, :already_used}
          end
        end
    end
  end

  def approve_device_code(_, _), do: {:error, :forbidden}

  @doc "Denies a pending device code so the polling CLI exits cleanly."
  def deny_device_code(raw_user_code) when is_binary(raw_user_code) do
    case normalize_user_code(raw_user_code) do
      nil ->
        {:error, :not_found}

      code ->
        now = DateTime.utc_now()

        {count, _} =
          from(d in DeviceCode,
            where:
              d.user_code == ^code and d.status == "pending" and d.expires_at > ^now
          )
          |> Repo.update_all(set: [status: "denied", updated_at: now])

        if count == 1, do: :ok, else: {:error, :not_found}
    end
  end

  def deny_device_code(_), do: {:error, :not_found}

  @doc """
  Polls a device code from the CLI. Once approved, atomically transitions `approved -> consumed`
  and mints a hashed `dk_cli_...` token whose raw value is returned once.
  """
  def poll_device_code(raw_device_code) when is_binary(raw_device_code) do
    hash = hash_token(raw_device_code)

    case Repo.get_by(DeviceCode, device_code_hash: hash) do
      nil ->
        {:error, :expired}

      %DeviceCode{} = record ->
        cond do
          expired?(record) ->
            {:error, :expired}

          record.status == "pending" ->
            :pending

          record.status == "denied" ->
            {:error, :access_denied}

          record.status == "consumed" ->
            {:error, :expired}

          record.status == "approved" ->
            consume_and_mint_token(record)
        end
    end
  end

  def poll_device_code(_), do: {:error, :expired}

  defp consume_and_mint_token(%DeviceCode{} = record) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      {count, _} =
        from(d in DeviceCode,
          where: d.id == ^record.id and d.status == "approved" and d.expires_at > ^now
        )
        |> Repo.update_all(set: [status: "consumed", updated_at: now])

      if count != 1 do
        Repo.rollback(:expired)
      end

      user =
        Repo.get_by(WorkspaceUser,
          id: record.workspace_user_id,
          workspace_id: record.workspace_id,
          status: "active"
        )

      workspace = Repo.get(Workspace, record.workspace_id)

      unless user && workspace do
        Repo.rollback(:access_denied)
      end

      raw_token = @token_prefix <> generate_secret(32)
      prefix = String.slice(raw_token, 0, 15)

      token =
        %Token{}
        |> Token.changeset(%{
          workspace_id: workspace.id,
          workspace_user_id: user.id,
          label: record.label,
          token_prefix: prefix,
          token_hash: hash_token(raw_token),
          last_used_at: now
        })
        |> Repo.insert!()

      %{
        token: raw_token,
        tokenId: token.id,
        tokenPrefix: token.token_prefix,
        label: token.label,
        workspace: %{
          id: workspace.id,
          name: workspace.name,
          slug: workspace.slug
        },
        user: %{
          id: user.id,
          name: user.name,
          email: user.email
        },
        canManageApps: Authz.can?(user, :manage_apps, workspace)
      }
    end)
  end

  @doc "Authenticates a `dk_cli_...` Bearer token, returning `{:ok, %{token, user, workspace}}`."
  def authenticate_token(raw_token) when is_binary(raw_token) do
    if String.starts_with?(raw_token, @token_prefix) do
      hash = hash_token(raw_token)

      query =
        from t in Token,
          join: u in WorkspaceUser,
          on: u.id == t.workspace_user_id and u.workspace_id == t.workspace_id,
          join: w in Workspace,
          on: w.id == t.workspace_id,
          where:
            t.token_hash == ^hash and is_nil(t.revoked_at) and u.status == "active",
          select: {t, u, w}

      case Repo.one(query) do
        {token, user, workspace} ->
          touch_last_used(token)
          {:ok, %{token: token, user: user, workspace: workspace}}

        nil ->
          :error
      end
    else
      :error
    end
  end

  def authenticate_token(_), do: :error

  def list_tokens(%WorkspaceUser{} = user) do
    from(t in Token,
      where:
        t.workspace_id == ^user.workspace_id and
          t.workspace_user_id == ^user.id and
          is_nil(t.revoked_at),
      order_by: [desc: t.inserted_at]
    )
    |> Repo.all()
    |> Enum.map(&serialize_token/1)
  end

  def revoke_token(%WorkspaceUser{} = user, token_id) when is_binary(token_id) do
    with {:ok, id} <- Ecto.UUID.cast(token_id) do
      now = DateTime.utc_now()

      {count, _} =
        from(t in Token,
          where:
            t.id == ^id and
              t.workspace_id == ^user.workspace_id and
              t.workspace_user_id == ^user.id and
              is_nil(t.revoked_at)
        )
        |> Repo.update_all(set: [revoked_at: now, updated_at: now])

      if count == 1, do: :ok, else: {:error, :not_found}
    else
      :error -> {:error, :not_found}
    end
  end

  def revoke_token(_, _), do: {:error, :not_found}

  def revoke_all_user_tokens(workspace_user_id) when is_binary(workspace_user_id) do
    now = DateTime.utc_now()

    {count, _} =
      from(t in Token,
        where: t.workspace_user_id == ^workspace_user_id and is_nil(t.revoked_at)
      )
      |> Repo.update_all(set: [revoked_at: now, updated_at: now])

    {:ok, count}
  end

  def revoke_current_token(%Token{id: id}) do
    now = DateTime.utc_now()

    from(t in Token, where: t.id == ^id and is_nil(t.revoked_at))
    |> Repo.update_all(set: [revoked_at: now, updated_at: now])

    :ok
  end

  def serialize_token(%Token{} = token) do
    %{
      id: token.id,
      label: token.label,
      prefix: token.token_prefix,
      lastUsedAt: token.last_used_at,
      insertedAt: token.inserted_at
    }
  end

  defp touch_last_used(%Token{id: id, last_used_at: last_used_at}) do
    now = DateTime.utc_now()

    if is_nil(last_used_at) or DateTime.diff(now, last_used_at, :second) >= 60 do
      from(t in Token, where: t.id == ^id)
      |> Repo.update_all(set: [last_used_at: now])
    end

    :ok
  end

  defp prune_expired_device_codes do
    cutoff = DateTime.add(DateTime.utc_now(), -3600, :second)
    from(d in DeviceCode, where: d.expires_at < ^cutoff) |> Repo.delete_all()
    :ok
  end

  defp expired?(%DeviceCode{expires_at: expires_at}) do
    DateTime.compare(DateTime.utc_now(), expires_at) != :lt
  end

  defp normalize_label(nil), do: "draftet-app CLI"

  defp normalize_label(label) when is_binary(label) do
    trimmed = String.trim(label) |> String.slice(0, 120)
    if trimmed == "", do: "draftet-app CLI", else: trimmed
  end

  defp normalize_label(_), do: "draftet-app CLI"

  def normalize_user_code(raw) when is_binary(raw) do
    cleaned =
      raw
      |> String.upcase()
      |> String.replace(~r/[^A-Z0-9]/, "")

    if byte_size(cleaned) == 8 do
      <<a::binary-size(4), b::binary-size(4)>> = cleaned
      "#{a}-#{b}"
    else
      nil
    end
  end

  def normalize_user_code(_), do: nil

  defp generate_user_code do
    len = length(@user_code_alphabet)

    chars =
      for _ <- 1..8 do
        idx = :rand.uniform(len) - 1
        Enum.at(@user_code_alphabet, idx)
      end

    {a, b} = Enum.split(chars, 4)
    "#{List.to_string(a)}-#{List.to_string(b)}"
  end

  defp generate_secret(bytes) do
    :crypto.strong_rand_bytes(bytes) |> Base.url_encode64(padding: false)
  end

  defp hash_token(raw) do
    :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
  end
end
