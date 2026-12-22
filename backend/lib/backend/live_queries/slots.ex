defmodule Backend.LiveQueries.Slots do
  @moduledoc """
  The database connections live queries may hold at once, for all workspaces together: half
  the pool, so the rest of the app always has the other half.

  A transition takes one slot for its snapshot's connection, waiting if it must (`acquire/0`),
  then as many more as are free for its runs, without waiting (`take/1`): a transition never
  waits while it holds a slot, so transitions can't hold every connection while their runs wait
  for one. A holder's slots all come back when it's done (`with_slot/1`) or exits.
  """

  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Takes one slot, waiting until one is free."
  def acquire, do: GenServer.call(__MODULE__, :acquire, :infinity)

  @doc "Takes up to `count` free slots without waiting: how many it took."
  def take(count) when count <= 0, do: 0
  def take(count), do: GenServer.call(__MODULE__, {:take, count})

  @doc "Runs `fun` with one slot, then gives back every slot the caller took."
  def with_slot(fun) do
    :ok = acquire()

    try do
      fun.()
    after
      GenServer.cast(__MODULE__, {:release_all, self()})
    end
  end

  @impl true
  def init(nil) do
    capacity = max(1, div(Backend.Repo.config()[:pool_size] || 10, 2))
    {:ok, %{free: capacity, holders: %{}, waiting: :queue.new()}}
  end

  @impl true
  def handle_call(:acquire, {pid, _} = from, state) do
    if state.free > 0 and :queue.is_empty(state.waiting),
      do: {:reply, :ok, grant(state, pid, 1)},
      else: {:noreply, %{state | waiting: :queue.in(from, state.waiting)}}
  end

  # Extra slots only when no transition waits for its first.
  def handle_call({:take, count}, {pid, _}, state) do
    taken = if :queue.is_empty(state.waiting), do: min(count, state.free), else: 0
    {:reply, taken, if(taken > 0, do: grant(state, pid, taken), else: state)}
  end

  @impl true
  def handle_cast({:release_all, pid}, state) do
    {count, _ref} = Map.get(state.holders, pid, {0, nil})
    {:noreply, release(state, pid, count)}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {count, _ref} = Map.get(state.holders, pid, {0, nil})
    {:noreply, release(state, pid, count)}
  end

  defp grant(state, pid, count) do
    holders =
      Map.update(state.holders, pid, {count, Process.monitor(pid)}, fn {held, ref} ->
        {held + count, ref}
      end)

    %{state | free: state.free - count, holders: holders}
  end

  defp release(state, pid, count) do
    state =
      case Map.get(state.holders, pid) do
        nil ->
          state

        {held, ref} when held <= count ->
          Process.demonitor(ref, [:flush])
          %{state | free: state.free + held, holders: Map.delete(state.holders, pid)}

        {held, ref} ->
          %{
            state
            | free: state.free + count,
              holders: Map.put(state.holders, pid, {held - count, ref})
          }
      end

    serve(state)
  end

  # Waiting transitions get freed slots in turn; those that went away meanwhile are skipped.
  defp serve(%{free: free} = state) when free > 0 do
    case :queue.out(state.waiting) do
      {{:value, {pid, _} = from}, waiting} ->
        state = %{state | waiting: waiting}

        if Process.alive?(pid) do
          GenServer.reply(from, :ok)
          serve(grant(state, pid, 1))
        else
          serve(state)
        end

      {:empty, _} ->
        state
    end
  end

  defp serve(state), do: state
end
