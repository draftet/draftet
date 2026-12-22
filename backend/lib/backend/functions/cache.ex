defmodule Backend.Functions.Cache do
  @moduledoc """
  What a call of an app's functions looks up besides rows, kept across calls: the app, its views,
  their tables' fields and indexes, and who may read and write what (`Backend.Authz`). Kept per
  workspace with the workspace's version (`workspace_versions`), which every change to any of
  it counts; a call reads the version first and uses what was kept at the same one. What it
  looks up besides is kept for the next call.

  A row's access through a view that filters on its cells (`:view_row_mask`) changes with the
  row, and whether a view has rows put in place by hand with its rows: neither is kept.
  """

  alias Backend.{Authz, Repo}
  alias Backend.Tables.ReadCache

  @key {__MODULE__, :version}
  # Answers kept per workspace at most; past it, the next call starts over.
  @max_answers 20_000

  @doc """
  Runs `fun` with what was kept for the workspace at its version now: `{result, version}`.
  Nested, it runs `fun` within the outer one's.
  """
  def with_cache(workspace_id, fun) do
    case Process.get(@key) do
      {^workspace_id, version} ->
        {fun.(), version}

      _ ->
        version = version(workspace_id)

        kept =
          case :ets.lookup(__MODULE__, workspace_id) do
            [{_, ^version, kept}] -> kept
            _ -> %{authz: %{}, read: %{}}
          end

        previous = Process.put(@key, {workspace_id, version})

        try do
          {{result, read}, authz} =
            Authz.with_shared_cache(kept.authz, fn -> ReadCache.with_shared(kept.read, fun) end)

          authz = Map.reject(authz, fn {key, _} -> row_scoped?(key) end)
          read = Map.filter(read, fn {key, _} -> definition?(key) end)

          if map_size(authz) + map_size(read) <= @max_answers,
            do: :ets.insert(__MODULE__, {workspace_id, version, %{authz: authz, read: read}}),
            else: :ets.delete(__MODULE__, workspace_id)

          {result, version}
        after
          if previous, do: Process.put(@key, previous), else: Process.delete(@key)
        end
    end
  end

  @doc "The version the current call reads at (`with_cache/2`)."
  def current_version do
    {_workspace_id, version} = Process.get(@key)
    version
  end

  @doc "`fun`'s answer for `key`, kept with the rest (`with_cache/2`)."
  def fetch(key, fun), do: ReadCache.fetch({__MODULE__, key}, fun)

  @doc """
  As `fetch/2` within a call of an app's functions, `fun.()` outside one. For what a function's
  commit looks up of what the version counts: it writes only rows, and holds the version
  (`hold/1`), so none of it changes before it commits.
  """
  def kept(key, fun), do: if(active?(), do: fetch(key, fun), else: fun.())

  @doc "Whether this runs within a call of an app's functions (`with_cache/2`)."
  def active?, do: Process.get(@key) != nil

  @doc """
  The workspace's version. Each workspace has one from its first call on, so a commit can hold
  it (`hold/1`).
  """
  def version(workspace_id) do
    workspace = Ecto.UUID.dump!(workspace_id)

    case Repo.query!("SELECT version FROM workspace_versions WHERE workspace_id = $1", [
           workspace
         ]).rows do
      [[version]] ->
        version

      [] ->
        Repo.query!(
          "INSERT INTO workspace_versions VALUES ($1, 0) ON CONFLICT (workspace_id) DO NOTHING",
          [workspace]
        )

        version(workspace_id)
    end
  end

  @doc """
  The workspace's version, in the current transaction, held until it ends: a change that counts
  waits for it, so it commits with what it read at that version.
  """
  def hold(workspace_id) do
    [[version]] =
      Repo.query!("SELECT version FROM workspace_versions WHERE workspace_id = $1 FOR SHARE", [
        Ecto.UUID.dump!(workspace_id)
      ]).rows

    version
  end

  @doc "Advances the workspace's version and drops its ETS cache entry."
  def bump!(workspace_id) do
    workspace = Ecto.UUID.dump!(workspace_id)

    Repo.query!(
      """
      INSERT INTO workspace_versions (workspace_id, version)
      VALUES ($1, 1)
      ON CONFLICT (workspace_id) DO UPDATE SET version = workspace_versions.version + 1
      """,
      [workspace]
    )

    if :ets.whereis(__MODULE__) != :undefined do
      :ets.delete(__MODULE__, workspace_id)
    end

    :ok
  end

  defp row_scoped?({:view_row_mask, _user_id, _row_id}), do: true
  defp row_scoped?(_key), do: false

  # Of a read's lookups (`Backend.Tables.ReadCache`), those the version counts the changes of.
  defp definition?({__MODULE__, _key}), do: true
  defp definition?({:fields, _workspace_id, _table_id}), do: true
  defp definition?({:row_indexes, _table_id}), do: true
  defp definition?({:block, _view_id}), do: true
  defp definition?(_key), do: false
end
