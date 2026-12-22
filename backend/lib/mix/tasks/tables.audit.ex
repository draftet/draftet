defmodule Mix.Tasks.Tables.Audit do
  use Mix.Task

  @shortdoc "Reports table-model integrity violations without modifying data"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    workspace_id = List.first(args)
    issues = Backend.Tables.Integrity.audit(workspace_id)

    Enum.each(issues, fn issue ->
      Mix.shell().error("#{issue.kind}: id=#{issue.id} related_id=#{inspect(issue.related_id)}")
    end)

    Mix.shell().info("table integrity issues: #{length(issues)}")
  end
end
