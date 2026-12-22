defmodule Backend.LiveQueries.Placement do
  @moduledoc """
  Where workspaces' live query servers (`Backend.LiveQueries.Server`) run, and how much memory
  their cached results take: one of these per node.

  Each server reports the bytes its results take (`report/4`). The node's results take at
  most `:node_bytes`; past it, the largest workspaces drop their least recently used results
  until they fit (`{:trim, bytes}`), each at most `:workspace_bytes` anyway. Every node
  publishes what it holds in `:syn` (`:live_query_nodes`), and a new workspace's server starts
  on the node with the most room (`choose_node/0`).

  A node above `:hand_off_above` of its limit for `:hand_off_after` hands a workspace to
  another, one at a time: the largest one not moved within `:moved_cooldown`, to the node with
  the most room that would still be below `:receive_below` of its own limit with it. The
  receiving node reserves the room first (`reserve/2`), checking its own numbers as they are,
  so two nodes can't fill one, and a workspace it receives can't make it hand off in turn: it
  stays below `:receive_below`, under `:hand_off_above`. Where no node has the room, the
  workspace stays and its results are dropped as needed. Settings are in `:live_query_cache`.
  """

  use GenServer

  require Logger

  @scope :live_query_nodes
  @group :nodes

  @defaults %{
    node_bytes: 512 * 1024 * 1024,
    workspace_bytes: 64 * 1024 * 1024,
    hand_off_above: 0.8,
    receive_below: 0.6,
    hand_off_after: 60_000,
    moved_cooldown: 600_000,
    check_every: 15_000,
    reservation_for: 120_000
  }

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "A setting of `:live_query_cache`."
  def limit(key) do
    Application.get_env(:backend, :live_query_cache, [])
    |> Keyword.get(key, Map.fetch!(@defaults, key))
  end

  @doc "A server's results take `bytes`; `moved_at` when it was moved to this node."
  def report(pid, workspace_id, bytes, moved_at),
    do: GenServer.cast(__MODULE__, {:report, pid, workspace_id, bytes, moved_at})

  @doc "The node a new workspace's server starts on: the one with the most room, this one if as much."
  def choose_node do
    nodes = nodes()
    here = Map.get(nodes, node())
    best = Enum.max_by(nodes, fn {_node, meta} -> room(meta) end, fn -> nil end)

    case {best, here} do
      {nil, _here} -> node()
      {{_node, meta}, %{} = here} when meta == here -> node()
      {{node, meta}, %{} = here} -> if room(meta) > room(here), do: node, else: node()
      {{node, _meta}, nil} -> node
    end
  end

  @doc """
  Asks `node` to keep room for a workspace of `bytes`: `:ok` if it would stay below
  `:receive_below` of its limit with it, `:full` otherwise.
  """
  def reserve(node, workspace_id, bytes) do
    GenServer.call({__MODULE__, node}, {:reserve, workspace_id, bytes}, 5_000)
  catch
    :exit, _reason -> :full
  end

  @doc """
  Which workspace to move where, if any: `{:move, owner, node}` or `:none`. `owners` are this
  node's servers (`%{pid, workspace_id, bytes, moved_at}`), `nodes` the others' published
  numbers (`%{node => %{bytes, reserved, limit}}`).
  """
  def plan(owners, nodes, now, settings \\ settings()) do
    owners
    |> Enum.filter(fn owner ->
      owner.bytes > 0 and
        (owner.moved_at == nil or now - owner.moved_at >= settings.moved_cooldown)
    end)
    |> Enum.sort_by(& &1.bytes, :desc)
    |> Enum.find_value(:none, fn owner ->
      nodes
      |> Enum.filter(fn {_node, meta} -> fits?(meta, owner.bytes, settings) end)
      |> Enum.max_by(fn {_node, meta} -> room(meta) end, fn -> nil end)
      |> case do
        nil -> nil
        {node, _meta} -> {:move, owner, node}
      end
    end)
  end

  @doc "Whether a node with `meta` would stay below `:receive_below` of its limit with `bytes` more."
  def fits?(meta, bytes, settings \\ settings()),
    do: meta.bytes + meta.reserved + bytes <= settings.receive_below * meta.limit

  defp room(meta), do: meta.limit - meta.bytes - meta.reserved

  defp settings, do: Map.new(@defaults, fn {key, _default} -> {key, limit(key)} end)

  defp nodes do
    Map.new(:syn.members(@scope, @group), fn {pid, meta} -> {node(pid), meta} end)
  catch
    _kind, _reason -> %{}
  end

  @impl true
  def init(:ok) do
    send(self(), :check)
    # owners: pid => %{workspace_id, bytes, moved_at, monitor}; reservations: workspace_id =>
    # {bytes, until}.
    {:ok, %{owners: %{}, reservations: %{}, over_since: nil}}
  end

  @impl true
  def handle_cast({:report, pid, workspace_id, bytes, moved_at}, state) do
    owner =
      case state.owners[pid] do
        nil -> %{workspace_id: workspace_id, monitor: Process.monitor(pid)}
        owner -> owner
      end

    owner = Map.merge(owner, %{pid: pid, bytes: bytes, moved_at: moved_at})

    state = %{
      state
      | owners: Map.put(state.owners, pid, owner),
        # What it reserved for this workspace is in its bytes now.
        reservations: Map.delete(state.reservations, workspace_id)
    }

    {:noreply, trim(state)}
  end

  @impl true
  def handle_call({:reserve, workspace_id, bytes}, _from, state) do
    state = expire(state)
    meta = meta(state)

    if fits?(meta, bytes) do
      until = now() + limit(:reservation_for)
      state = %{state | reservations: Map.put(state.reservations, workspace_id, {bytes, until})}
      {:reply, :ok, publish(state)}
    else
      {:reply, :full, state}
    end
  end

  @impl true
  def handle_info(:check, state) do
    Process.send_after(self(), :check, limit(:check_every))
    state = state |> expire() |> publish()
    {:noreply, maybe_hand_off(state)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply, %{state | owners: Map.delete(state.owners, pid)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Past the node's limit, the largest workspaces drop results until it fits.
  defp trim(state) do
    total = total(state)
    excess = total - limit(:node_bytes)

    if excess > 0 do
      state.owners
      |> Map.values()
      |> Enum.sort_by(& &1.bytes, :desc)
      |> Enum.reduce_while(excess, fn owner, excess ->
        if excess <= 0 do
          {:halt, excess}
        else
          cut = min(owner.bytes, excess)
          send(owner.pid, {:trim, owner.bytes - cut})
          {:cont, excess - cut}
        end
      end)
    end

    state
  end

  defp maybe_hand_off(state) do
    over? = total(state) > limit(:hand_off_above) * limit(:node_bytes)

    cond do
      not over? ->
        %{state | over_since: nil}

      state.over_since == nil ->
        %{state | over_since: now()}

      now() - state.over_since < limit(:hand_off_after) ->
        state

      true ->
        others = Map.delete(nodes(), node())

        case plan(Map.values(state.owners), others, now()) do
          {:move, owner, node} ->
            if reserve(node, owner.workspace_id, owner.bytes) == :ok do
              Logger.info("moving live queries of #{owner.workspace_id} to #{node}")
              send(owner.pid, {:hand_off, node})
              # The next one only after another while over.
              %{state | over_since: now()}
            else
              state
            end

          :none ->
            state
        end
    end
  end

  defp publish(state) do
    :syn.join(@scope, @group, self(), meta(state))
    state
  catch
    _kind, _reason -> state
  end

  defp meta(state) do
    reserved = state.reservations |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.sum()
    %{bytes: total(state), reserved: reserved, limit: limit(:node_bytes)}
  end

  defp expire(state) do
    now = now()

    %{
      state
      | reservations: Map.filter(state.reservations, fn {_ws, {_b, until}} -> until > now end)
    }
  end

  defp total(state), do: state.owners |> Map.values() |> Enum.map(& &1.bytes) |> Enum.sum()

  defp now, do: System.monotonic_time(:millisecond)
end
