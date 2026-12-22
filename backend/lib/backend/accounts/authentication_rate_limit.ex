defmodule Backend.Accounts.AuthenticationRateLimit do
  alias Backend.Repo

  @spec check(String.t(), term(), pos_integer(), pos_integer()) ::
          :ok | {:error, {:rate_limited, pos_integer()}}
  def check(action, discriminator, limit, window_seconds)
      when is_binary(action) and is_integer(limit) and limit > 0 and is_integer(window_seconds) and
             window_seconds > 0 do
    now = DateTime.utc_now()
    cutoff = DateTime.add(now, -window_seconds, :second)
    expires_at = DateTime.add(now, window_seconds, :second)

    key =
      :crypto.mac(
        :hmac,
        :sha256,
        BackendWeb.Endpoint.config(:secret_key_base),
        action <> "\0" <> inspect(discriminator)
      )

    %{rows: [[count, window_started_at]]} =
      Repo.query!(
        """
        INSERT INTO authentication_rate_limits AS rate_limit
          (key, count, window_started_at, expires_at)
        VALUES ($1, 1, $2, $3)
        ON CONFLICT (key) DO UPDATE SET
          count = CASE
            WHEN rate_limit.window_started_at <= $4 THEN 1
            ELSE rate_limit.count + 1
          END,
          window_started_at = CASE
            WHEN rate_limit.window_started_at <= $4 THEN $2
            ELSE rate_limit.window_started_at
          END,
          expires_at = $3
        RETURNING count, window_started_at
        """,
        [key, now, expires_at, cutoff]
      )

    if count <= limit do
      :ok
    else
      window_started_at = as_utc_datetime(window_started_at)
      elapsed = max(DateTime.diff(now, window_started_at, :second), 0)
      {:error, {:rate_limited, max(window_seconds - elapsed, 1)}}
    end
  end

  defp as_utc_datetime(%DateTime{} = datetime), do: datetime
  defp as_utc_datetime(%NaiveDateTime{} = datetime), do: DateTime.from_naive!(datetime, "Etc/UTC")
end
