defmodule Backend.Apps.Uploads do
  @moduledoc """
  Single-use signed upload tokens (`ctx.files.generateUploadUrl()`) and per-user upload rate
  limiting for `POST /api/apps/:app_id/files`.

  App mutations and actions can mint a short-lived, single-use upload token scoped to the
  calling user and app so the app's own authorization logic controls who may upload images.
  """

  @table :backend_app_upload_state
  @token_salt "app_file_upload_v1"
  @default_ttl_seconds 600

  @doc "Ensures the ETS table for single-use nonces and rate-limit buckets exists."
  def init_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    end

    :ok
  end

  @doc """
  Mints a short-lived, single-use upload token for `app_block_id` and `caller_id` (or `nil` for
  a server key). Defaults to `kind: "image"` so existing app grants remain image-only unless the
  app explicitly opts into `kind: "any"` (and optionally `max_bytes`).
  """
  def issue_token(app_block_id, workspace_id, caller_id, opts \\ [])
      when is_binary(app_block_id) and is_binary(workspace_id) do
    nonce = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
    kind = if Keyword.get(opts, :kind) in [:any, "any"], do: "any", else: "image"
    max_bytes = Keyword.get(opts, :max_bytes)

    payload =
      %{
        "a" => app_block_id,
        "w" => workspace_id,
        "u" => caller_id,
        "n" => nonce,
        "k" => kind
      }
      |> then(fn p -> if is_integer(max_bytes) and max_bytes > 0, do: Map.put(p, "m", max_bytes), else: p end)

    token = Phoenix.Token.sign(BackendWeb.Endpoint, @token_salt, payload)

    %{
      uploadToken: token,
      uploadUrl:
        "/api/apps/#{URI.encode(app_block_id)}/files?uploadToken=#{URI.encode_www_form(token)}",
      uploadInitUrl: "/api/apps/#{URI.encode(app_block_id)}/files/uploads",
      expiresInSeconds: ttl_seconds()
    }
  end

  @doc """
  Verifies a signed upload token and marks its nonce consumed so it cannot be replayed.
  Returns `:ok` (or use `consume_token_with_claims/4` for `{:ok, %{kind, max_bytes}}`).
  """
  def consume_token(token, app_block_id, workspace_id, user_id) do
    case consume_token_with_claims(token, app_block_id, workspace_id, user_id) do
      {:ok, _claims} -> :ok
      error -> error
    end
  end

  def consume_token_with_claims(token, app_block_id, workspace_id, user_id)
      when is_binary(token) and is_binary(app_block_id) and is_binary(workspace_id) and
             is_binary(user_id) do
    init_table()

    case Phoenix.Token.verify(BackendWeb.Endpoint, @token_salt, token, max_age: ttl_seconds()) do
      {:ok, %{"a" => ^app_block_id, "w" => ^workspace_id, "u" => token_user, "n" => nonce} = payload}
      when is_binary(nonce) and (is_nil(token_user) or token_user == user_id) ->
        now = System.os_time(:second)
        expires_at = now + ttl_seconds()
        prune_expired(now)

        if :ets.insert_new(@table, {{:nonce, nonce}, expires_at}) do
          kind = if Map.get(payload, "k") == "any", do: :any, else: :image
          max_bytes = Map.get(payload, "m")
          {:ok, %{kind: kind, max_bytes: max_bytes}}
        else
          {:error, :already_used}
        end

      {:ok, _mismatched} ->
        {:error, :invalid_token}

      {:error, :expired} ->
        {:error, :expired_token}

      {:error, _reason} ->
        {:error, :invalid_token}
    end
  end

  def consume_token_with_claims(_, _, _, _), do: {:error, :invalid_token}

  @doc """
  Enforces a per-user per-minute upload rate limit configured via `Backend.Limits` (`:uploads_rpm`).
  Returns `:ok` or `{:error, :rate_limited, retry_after_seconds}`.
  """
  def check_rate_limit(workspace_id, user_id)
      when is_binary(workspace_id) and is_binary(user_id) do
    case Keyword.fetch(Application.get_env(:backend, __MODULE__, []), :max_uploads_per_minute) do
      {:ok, explicit} ->
        Backend.RateLimit.check(workspace_id, :uploads, user_id, limit: explicit)

      :error ->
        Backend.RateLimit.check(workspace_id, :uploads, user_id)
    end
  end

  @doc "Resets ETS state (intended for tests)."
  def reset_for_test do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
    end

    Backend.RateLimit.reset_for_test()
    :ok
  end

  defp ttl_seconds do
    Application.get_env(:backend, __MODULE__, [])[:ttl_seconds] || @default_ttl_seconds
  end

  defp prune_expired(now) do
    # Opportunistic lightweight cleanup when table grows.
    if :ets.info(@table, :size) > 10_000 do
      current_minute = div(now, 60)

      :ets.select_delete(@table, [
        {{{:nonce, :_}, :"$1"}, [{:<, :"$1", now}], [true]},
        {{{:rate, :_, :_, :"$1"}, :_}, [{:<, :"$1", current_minute - 1}], [true]}
      ])
    end

    :ok
  end
end
