defmodule Backend.Workflows.BuildRowIndex do
  @moduledoc """
  Fills a table's new index (`Backend.Tables.RowIndexes.build!/1`). Run again after a restart,
  it starts over: rows already filled keep their entries.
  """

  use Endurant.Workflow, version: "1"

  workflow do
    queue("row_indexes")
    unique_id(fn %{"index_id" => index_id} -> "build-row-index-" <> index_id end)
  end

  @impl Endurant.Workflow
  def run(_version, %{"index_id" => index_id} = input) do
    task(
      input,
      "build",
      fn _ ->
        Backend.Monitoring.job("build", fn -> Backend.Tables.RowIndexes.build!(index_id) end)
      end,
      retry: [max_attempts: 5, backoff: :exponential, base_ms: 1_000, max_ms: 60_000]
    )
  end
end
