defmodule Backend.Functions.Turns do
  @moduledoc """
  Turns of mutations that change the same data (`Backend.Functions`): one that hit another's
  writes waits here until those before it are done, then runs again, instead of all running at
  once and all but one in vain. Waiting takes neither a database connection nor a function runner.

  A turn is for keys: rows (`{:row, id}`), or a table (`{:table, id}`) for what reads a range of
  it. A call gets all of its keys at once, first come first, so none holds one while it waits for
  another. Mutations that never conflicted take no turn, but one about to write a row of someone's
  turn (`taken/1`) waits for its own, or those with a turn would conflict again.

  It only saves runs in vain: what is committed is right because commits check what was read.
  Each Phoenix node has its own turns; mutations of different nodes still conflict and run again.
  """

  use GenServer

  # So many wait for the same data at most: those after them wouldn't get their turn in time.
  @max_waiting 50
  @holding {__MODULE__, :holding}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Waits up to `wait_ms` for a turn for `keys`, instead of the turn the process has, if any:
  `:ok`, or `{:error, :timed_out | :queue_full}`. It ends with `release/0`, or the process.
  """
  def take(keys, wait_ms) do
    Process.put(@holding, true)
    started = System.monotonic_time()

    # The server ends the wait, not the call: a turn given to a call that gave up would stay taken.
    answer =
      Backend.Monitoring.span("wait for turn", fn ->
        GenServer.call(__MODULE__, {:take, keys, wait_ms}, :infinity)
      end)

    result =
      case answer do
        :ok -> "started"
        {:error, reason} -> Atom.to_string(reason)
      end

    :telemetry.execute(
      [:backend, :functions, :turn_wait],
      %{duration: System.monotonic_time() - started},
      %{result: result}
    )

    answer
  end

  @doc "Ends the process's turn, if it has one."
  def release do
    if Process.delete(@holding), do: GenServer.cast(__MODULE__, {:release, self()})
    :ok
  end

  @doc "Those of `keys` that are another process's turn now."
  def taken(keys) do
    for key <- keys, [{_key, pid}] <- [:ets.lookup(__MODULE__, key)], pid != self(), do: key
  end

  @impl true
  def init(nil) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    # Turns by process, and those waiting for one, first come first.
    {:ok, %{turns: %{}, waiting: []}}
  end

  @impl true
  def handle_call({:take, keys, wait_ms}, {pid, _tag} = from, state) do
    state = drop(state, pid)

    call = %{
      pid: pid,
      from: from,
      keys: keys,
      monitor: Process.monitor(pid),
      timer: Process.send_after(self(), {:wait_over, from}, wait_ms)
    }

    waiting = Enum.count(state.waiting, &Enum.any?(keys, fn key -> key in &1.keys end))

    if waiting >= @max_waiting do
      forget(call)
      {:reply, {:error, :queue_full}, state}
    else
      {:noreply, grant(%{state | waiting: state.waiting ++ [call]})}
    end
  end

  @impl true
  def handle_cast({:release, pid}, state), do: {:noreply, drop(state, pid)}

  @impl true
  def handle_info({:wait_over, from}, state) do
    # None when it got its turn as its time ran out.
    {over, waiting} = Enum.split_with(state.waiting, &(&1.from == from))

    for call <- over do
      forget(call)
      GenServer.reply(from, {:error, :timed_out})
    end

    # Those after it may have waited only for it.
    {:noreply, grant(%{state | waiting: waiting})}
  end

  def handle_info({:DOWN, _monitor, :process, pid, _reason}, state),
    do: {:noreply, drop(state, pid)}

  def handle_info(_message, state), do: {:noreply, state}

  defp drop(state, pid) do
    {turn, turns} = Map.pop(state.turns, pid)
    {gone, waiting} = Enum.split_with(state.waiting, &(&1.pid == pid))

    if turn, do: for(key <- turn.keys, do: :ets.delete(__MODULE__, key))
    Enum.each(List.wrap(turn) ++ gone, &forget/1)

    if turn || gone != [],
      do: grant(%{state | turns: turns, waiting: waiting}),
      else: state
  end

  # Gives a turn to each whose keys are free and not waited for by one before it.
  defp grant(state) do
    {waiting, {turns, _ahead}} =
      Enum.flat_map_reduce(state.waiting, {state.turns, MapSet.new()}, fn call, {turns, ahead} ->
        if Enum.any?(call.keys, &(&1 in ahead or :ets.member(__MODULE__, &1))) do
          {[call], {turns, MapSet.union(ahead, MapSet.new(call.keys))}}
        else
          Process.cancel_timer(call.timer)
          :ets.insert(__MODULE__, for(key <- call.keys, do: {key, call.pid}))
          GenServer.reply(call.from, :ok)
          {[], {Map.put(turns, call.pid, call), ahead}}
        end
      end)

    %{state | waiting: waiting, turns: turns}
  end

  defp forget(call) do
    Process.cancel_timer(call.timer)
    Process.demonitor(call.monitor, [:flush])
  end
end
