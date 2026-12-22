defmodule Backend.Tables.ReadCache do
  @moduledoc """
  A table's definitions (its live fields, its row indexes, its views) looked up once per read.
  A read of rows looks them up in several places (checking the view, planning the query,
  serializing, its read set); within `with_cache/1` the first lookup answers the others.

  Only around reads: nothing in it changes them. A write may, so none runs inside one.
  """

  @cache_key {__MODULE__, :cache}

  def with_cache(fun) when is_function(fun, 0) do
    case Process.get(@cache_key) do
      nil ->
        Process.put(@cache_key, %{})

        try do
          fun.()
        after
          Process.delete(@cache_key)
        end

      _cache ->
        fun.()
    end
  end

  @doc """
  Runs `fun` with the definitions in `cache`, kept across reads with the workspace's version
  (`Backend.Functions.Cache`): `{result, cache}` with what it looked up added.
  """
  def with_shared(cache, fun) when is_map(cache) and is_function(fun, 0) do
    previous = Process.put(@cache_key, cache)

    try do
      result = fun.()
      {result, Process.get(@cache_key) || %{}}
    after
      if previous, do: Process.put(@cache_key, previous), else: Process.delete(@cache_key)
    end
  end

  @doc "`fun`'s answer for `key`: once within `with_cache/1`, each time outside it."
  def fetch(key, fun) when is_function(fun, 0) do
    case Process.get(@cache_key) do
      nil ->
        fun.()

      cache ->
        case Map.fetch(cache, key) do
          {:ok, value} ->
            value

          :error ->
            value = fun.()
            Process.put(@cache_key, Map.put(Process.get(@cache_key) || cache, key, value))
            value
        end
    end
  end
end
