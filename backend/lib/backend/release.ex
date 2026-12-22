defmodule Backend.Release do
  @moduledoc """
  Used for executing database release tasks when run in production without Mix installed.
  """

  @app :backend

  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Creates a workspace and its initial owner account from the CLI, regardless of
  `WORKSPACE_REGISTRATION`.

  Example:

      /app/bin/backend eval 'Backend.Release.create_workspace(%{
        workspace_name: "Acme",
        workspace_slug: "acme",
        name: "Alice",
        email: "alice@example.com",
        password: "change-me-now-1234"
      })'
  """
  def create_workspace(attrs) when is_map(attrs) do
    if is_nil(Process.whereis(Backend.Repo)) do
      load_app()
      endpoint_cfg = Application.get_env(@app, BackendWeb.Endpoint, [])
      Application.put_env(@app, BackendWeb.Endpoint, Keyword.put(endpoint_cfg, :server, false))
      {:ok, _} = Application.ensure_all_started(@app)
    end

    case Backend.Accounts.register_workspace(attrs) do
      {:ok, {user, workspace, _identity, _root}} ->
        IO.puts(
          "Created workspace #{workspace.name} (slug: #{workspace.slug}, id: #{workspace.id}) with owner #{user.email}"
        )

        {:ok, workspace}

      {:error, %Ecto.Changeset{} = changeset} ->
        errors =
          Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
            Enum.reduce(opts, msg, fn {key, value}, acc ->
              String.replace(acc, "%{#{key}}", to_string(value))
            end)
          end)

        raise "Failed to create workspace: #{inspect(errors)}"

      {:error, reason} ->
        raise "Failed to create workspace: #{inspect(reason)}"
    end
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    Application.ensure_all_started(:ssl)
    Application.load(@app)
  end
end
