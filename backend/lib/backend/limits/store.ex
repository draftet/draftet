defmodule Backend.Limits.Store do
  @moduledoc """
  Owns the ETS tables for `Backend.Limits` and `Backend.RateLimit` and listens for cross-node
  invalidation broadcasts over `Backend.PubSub`.
  """

  use GenServer

  alias Backend.{Limits, RateLimit}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    if :ets.whereis(Limits.ets_table()) == :undefined do
      :ets.new(Limits.ets_table(), [:named_table, :public, :set, read_concurrency: true])
    end

    if :ets.whereis(RateLimit.ets_table()) == :undefined do
      :ets.new(RateLimit.ets_table(), [:named_table, :public, :set, write_concurrency: true])
    end

    if Process.whereis(Backend.PubSub) do
      Phoenix.PubSub.subscribe(Backend.PubSub, Limits.pubsub_topic())
    end

    {:ok, %{}}
  end

  @impl true
  def handle_info({:workspace_limits_changed, workspace_id}, state) do
    if :ets.whereis(Limits.ets_table()) != :undefined do
      :ets.delete(Limits.ets_table(), workspace_id)
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}
end
