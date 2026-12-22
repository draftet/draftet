defmodule Backend.Agents.Streams do
  @moduledoc """
  The latest streamed version of each running activity (`Backend.Agents.stream_activity/3`), for
  those who open its session while it streams. Gone once the activity is written, and kept by
  the node that received it.
  """
  use GenServer

  @table __MODULE__

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def put(session_id, %{id: id} = activity), do: :ets.insert(@table, {id, session_id, activity})
  def delete(activity_id), do: :ets.delete(@table, activity_id)

  def for_session(session_id),
    do: :ets.select(@table, [{{:_, session_id, :"$1"}, [], [:"$1"]}])

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    {:ok, nil}
  end
end
