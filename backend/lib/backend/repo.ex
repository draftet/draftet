defmodule Backend.Repo do
  use Ecto.Repo,
    otp_app: :backend,
    adapter: Ecto.Adapters.Postgres

  @doc """
  Runs `fun` in a read-only transaction that sees one snapshot throughout: what it reads
  agrees, however much commits meanwhile. Under the test sandbox, where everything runs in one
  transaction already, it's a plain one.
  """
  def snapshot(fun) when is_function(fun, 0) do
    transaction(fn ->
      if config()[:pool] != Ecto.Adapters.SQL.Sandbox,
        do: query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")

      fun.()
    end)
  end

  @timeout_key {__MODULE__, :statement_timeout}

  @doc """
  Runs `fun` with each of its statements stopped after `ms` milliseconds: one that runs longer
  raises `Backend.Tables.TooSlow` with `message`. In a transaction, `fun` runs in a savepoint,
  undone when stopped: the transaction goes on. Within another call, `fun` keeps that call's
  limit.
  """
  def with_statement_timeout(ms, message, fun) when is_integer(ms) and is_function(fun, 0) do
    if Process.get(@timeout_key) do
      fun.()
    else
      Process.put(@timeout_key, ms)

      try do
        if in_transaction?(),
          do: timed_in_transaction(ms, message, fun),
          else: timed(ms, message, fun)
      after
        Process.delete(@timeout_key)
      end
    end
  end

  defp timed_in_transaction(ms, message, fun) do
    query!("SAVEPOINT statement_timeout")
    query!("SELECT set_config('statement_timeout', $1, true)", [Integer.to_string(ms)])

    try do
      fun.()
    rescue
      error in Postgrex.Error ->
        if canceled?(error) do
          query!("ROLLBACK TO SAVEPOINT statement_timeout")
          raise Backend.Tables.TooSlow, message: message
        else
          reraise error, __STACKTRACE__
        end
    else
      result ->
        # Back to the session's: nothing else sets one.
        query!("SET LOCAL statement_timeout TO DEFAULT")
        query!("RELEASE SAVEPOINT statement_timeout")
        result
    end
  end

  defp timed(ms, message, fun) do
    checkout(fn ->
      query!("SELECT set_config('statement_timeout', $1, false)", [Integer.to_string(ms)])

      try do
        fun.()
      rescue
        error in Postgrex.Error ->
          if canceled?(error),
            do: raise(Backend.Tables.TooSlow, message: message),
            else: reraise(error, __STACKTRACE__)
      after
        query!("RESET statement_timeout")
      end
    end)
  end

  defp canceled?(error), do: match?(%{postgres: %{code: :query_canceled}}, error)
end
