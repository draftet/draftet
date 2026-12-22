defmodule Backend.Accounts.AuthenticationCleanup do
  @moduledoc false

  alias Backend.Repo

  @default_batch_size 1_000

  @expired_record_queries [
    workspace_login_codes: """
    WITH expired AS (
      SELECT token
      FROM workspace_login_codes
      WHERE expires_at <= $1
      ORDER BY expires_at
      LIMIT $2
    )
    DELETE FROM workspace_login_codes AS record
    USING expired
    WHERE record.token = expired.token
    """,
    authentication_connection_tests: """
    WITH expired AS (
      SELECT id
      FROM authentication_connection_tests
      WHERE expires_at <= $1
      ORDER BY expires_at
      LIMIT $2
    )
    DELETE FROM authentication_connection_tests AS record
    USING expired
    WHERE record.id = expired.id
    """,
    authentication_rate_limits: """
    WITH expired AS (
      SELECT key
      FROM authentication_rate_limits
      WHERE expires_at <= $1
      ORDER BY expires_at
      LIMIT $2
    )
    DELETE FROM authentication_rate_limits AS record
    USING expired
    WHERE record.key = expired.key
    """,
    app_oauth_grants: """
    WITH expired AS (
      SELECT id
      FROM app_oauth_grants
      WHERE (code_hash IS NOT NULL AND code_expires_at <= $1)
         OR (revoked_at IS NOT NULL AND revoked_at <= ($1::timestamptz - INTERVAL '30 days'))
      ORDER BY COALESCE(code_expires_at, revoked_at)
      LIMIT $2
    )
    DELETE FROM app_oauth_grants AS record
    USING expired
    WHERE record.id = expired.id
    """,
    app_oauth_refresh_tokens: """
    WITH expired AS (
      SELECT id
      FROM app_oauth_refresh_tokens
      WHERE used_at IS NOT NULL
        AND used_at <= ($1::timestamptz - INTERVAL '30 days')
      ORDER BY used_at
      LIMIT $2
    )
    DELETE FROM app_oauth_refresh_tokens AS record
    USING expired
    WHERE record.id = expired.id
    """,
    agent_grants: """
    WITH expired AS (
      SELECT id
      FROM agent_grants
      WHERE (code_hash IS NOT NULL AND code_expires_at <= $1)
         OR (revoked_at IS NOT NULL AND revoked_at <= ($1::timestamptz - INTERVAL '30 days'))
      ORDER BY COALESCE(code_expires_at, revoked_at)
      LIMIT $2
    )
    DELETE FROM agent_grants AS record
    USING expired
    WHERE record.id = expired.id
    """,
    agent_refresh_tokens: """
    WITH expired AS (
      SELECT id
      FROM agent_refresh_tokens
      WHERE used_at IS NOT NULL
        AND used_at <= ($1::timestamptz - INTERVAL '30 days')
      ORDER BY used_at
      LIMIT $2
    )
    DELETE FROM agent_refresh_tokens AS record
    USING expired
    WHERE record.id = expired.id
    """,
    oauth_clients: """
    WITH stale AS (
      SELECT c.id
      FROM oauth_clients AS c
      WHERE c.inserted_at <= ($1::timestamptz - INTERVAL '1 day')
        AND NOT EXISTS (SELECT 1 FROM agent_grants AS g WHERE g.client_id = c.id)
      ORDER BY c.inserted_at
      LIMIT $2
    )
    DELETE FROM oauth_clients AS record
    USING stale
    WHERE record.id = stale.id
    """
  ]

  @spec run(keyword()) :: %{String.t() => non_neg_integer()}
  def run(opts \\ []) do
    expired_before = Keyword.get(opts, :expired_before, DateTime.utc_now())
    batch_size = Keyword.get(opts, :batch_size, @default_batch_size)

    validate_options!(expired_before, batch_size)

    temporary_counts =
      Map.new(@expired_record_queries, fn {name, query} ->
        {Atom.to_string(name), delete_all_batches(query, expired_before, batch_size, 0)}
      end)

    Map.put(
      temporary_counts,
      "workspace_sessions",
      delete_session_batches(expired_before, batch_size, 0)
    )
  end

  defp delete_session_batches(expired_before, batch_size, deleted) do
    %{num_rows: count, rows: rows} =
      Repo.query!(
        """
        WITH expired AS (
          SELECT token
          FROM workspace_sessions
          WHERE expires_at <= $1
          ORDER BY expires_at
          LIMIT $2
        )
        DELETE FROM workspace_sessions AS record
        USING expired
        WHERE record.token = expired.token
        RETURNING record.token
        """,
        [expired_before, batch_size]
      )

    rows
    |> Enum.map(&hd/1)
    |> Backend.Realtime.disconnect_session_token_hashes()

    total = deleted + count

    if count == batch_size,
      do: delete_session_batches(expired_before, batch_size, total),
      else: total
  end

  defp delete_all_batches(query, expired_before, batch_size, deleted) do
    %{num_rows: count} = Repo.query!(query, [expired_before, batch_size])
    total = deleted + count

    if count == batch_size do
      delete_all_batches(query, expired_before, batch_size, total)
    else
      total
    end
  end

  defp validate_options!(%DateTime{}, batch_size) when is_integer(batch_size) and batch_size > 0,
    do: :ok

  defp validate_options!(expired_before, batch_size) do
    raise ArgumentError,
          "expected :expired_before to be a DateTime and :batch_size to be a positive integer, " <>
            "got: #{inspect(expired_before)}, #{inspect(batch_size)}"
  end
end
