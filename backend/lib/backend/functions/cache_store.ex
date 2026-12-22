defmodule Backend.Functions.CacheStore do
  @moduledoc """
  Dedicated supervised owner for long-lived ETS tables used by app functions, blobs, and uploads.

  Keeping ownership here ensures runner pool restarts never wipe cached analyses, workspace
  invalidation state, upload tickets, or blob bytes.
  """

  use GenServer

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @impl true
  def init(nil) do
    ensure_table(:backend_function_analyses, [:named_table, :public, :set, read_concurrency: true])
    ensure_table(Backend.Functions.Cache, [:named_table, :public, :set, read_concurrency: true])
    Backend.Apps.Uploads.init_table()
    Backend.Apps.Blobs.init_table()
    {:ok, %{}}
  end

  defp ensure_table(name, opts) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, opts)
    end
  end
end
