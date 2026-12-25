defmodule Backend.Monitoring.Product do
  @moduledoc """
  How much Draftet is used, for whoever hosts it: totals over all workspaces, among the metrics
  (`Backend.Monitoring.Metrics`). Counted from what the database holds anyway: nothing is
  recorded about anyone for it, and nothing here names a person or a workspace.

  What few people or workspaces did could be traced to them: below `@min_group` it shows as 0.
  Each server counts for the whole installation, so with several take the highest, not the sum.
  """

  require Logger

  alias Backend.Repo

  @min_group 5
  @periods [{"1d", 1}, {"7d", 7}, {"30d", 30}]
  # A day says little about what a workspace uses.
  @feature_periods [{"7d", 7}, {"30d", 30}]
  @opts [timeout: 60_000, log: false]

  # A session's `last_seen_at` is at most minutes old. Signing out deletes the session, so who
  # did and hasn't come back isn't counted.
  @active """
  SELECT count(DISTINCT u.id), count(DISTINCT u.workspace_id)
  FROM workspace_sessions s JOIN workspace_users u ON u.id = s.workspace_user_id
  WHERE s.last_seen_at > $1 AND u.status = 'active' AND u.account_type NOT IN ('agent', 'app')
  """

  @sizes """
  SELECT
    (SELECT count(*) FROM workspace_users
     WHERE status = 'active' AND account_type NOT IN ('agent', 'app')),
    (SELECT count(*) FROM workspaces WHERE state <> 'suspended'),
    (SELECT count(*) FROM blocks WHERE type = 'page' AND alive AND NOT table_row),
    (SELECT count(*) FROM blocks WHERE type = 'table' AND alive),
    (SELECT count(*) FROM blocks WHERE type = 'app' AND alive)
  """

  # Not from the pages' history, which is kept for a day unless configured.
  @features """
  SELECT
    count(*) FILTER (WHERE w.id IN (
      SELECT workspace_id FROM blocks
      WHERE updated_at > $1 AND updated_by IS NOT NULL AND NOT table_row
        AND type NOT IN ('table', 'table_view', 'database_view', 'agent', 'app'))),
    count(*) FILTER (WHERE EXISTS (
      SELECT 1 FROM blocks b JOIN table_rows r ON r.table_id = b.id
      WHERE b.workspace_id = w.id AND b.type = 'table' AND r.alive AND r.created_at > $1)),
    count(*) FILTER (WHERE EXISTS (
      SELECT 1 FROM messages m WHERE m.workspace_id = w.id AND m.inserted_at > $1)),
    count(*) FILTER (WHERE EXISTS (
      SELECT 1 FROM agent_sessions a WHERE a.workspace_id = w.id AND a.updated_at > $1)),
    count(*) FILTER (WHERE EXISTS (
      SELECT 1 FROM app_deployments d WHERE d.workspace_id = w.id AND d.inserted_at > $1)),
    count(*) FILTER (WHERE w.id IN (
      SELECT workspace_id FROM branches WHERE kind = 'manual' AND inserted_at > $1))
  FROM workspaces w
  """

  @doc "Counts, and reports as `[:backend, :product, _]` events. Never raises: it's tried again."
  def measure do
    now = DateTime.utc_now()

    for {period, days} <- @periods do
      [people, workspaces] = count(@active, [ago(now, days)])
      report(:active, hide_few(people), %{kind: "people", period: period})
      report(:active, hide_few(workspaces), %{kind: "workspaces", period: period})
    end

    for {period, days} <- @feature_periods,
        {feature, workspaces} <-
          Enum.zip(~w(pages tables chat agents apps branches), count(@features, [ago(now, days)])),
        do: report(:feature, hide_few(workspaces), %{feature: feature, period: period})

    for {kind, count} <- Enum.zip(~w(people workspaces pages tables apps), count(@sizes, [])),
        do: report(:size, count, %{kind: kind})

    :ok
  rescue
    error -> Logger.warning("couldn't count usage: " <> Exception.message(error))
  catch
    :exit, _reason -> Logger.warning("couldn't count usage: the database didn't answer")
  end

  defp count(query, params), do: hd(Repo.query!(query, params, @opts).rows)

  defp ago(now, days), do: now |> DateTime.add(-days, :day) |> DateTime.to_naive()

  defp report(event, count, tags),
    do: :telemetry.execute([:backend, :product, event], %{count: count}, tags)

  defp hide_few(count),
    do:
      if(count < Application.get_env(:backend, :product_min_group, @min_group),
        do: 0,
        else: count
      )
end
