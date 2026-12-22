defmodule Mix.Tasks.Search.Reindex do
  @shortdoc "Reindexes all workspaces into the configured search backend"
  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.start")
    :ok = Backend.Search.ensure_ready()
    :ok = Backend.Search.reindex_all()
    Mix.shell().info("Reindexed all workspaces into #{Backend.Search.backend().name()}.")
  end
end
