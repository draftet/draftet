defmodule Backend.Functions.Runners do
  @moduledoc """
  Rendezvous consistent-hash pool of standalone `function-runner` daemons
  (`Backend.Functions.Runner`).

  Discovery modes (configured on `:backend, Backend.Functions`):
    * `urls: ["unix:///run/n/runner.sock"]` or `["tcp://host1:9090", "tcp://host2:9090"]`
    * `dns: "n-runner.internal:9090"` — asynchronously resolves A/AAAA records every 5s and
      retains the last known-good set on transient DNS failures
    * `managed_socket: true` — test/local fallback that starts one isolated `function-runner`
      daemon on a private Unix socket with an empty OS environment (`env: []`, zero secrets)
      and `--exit-on-stdin-eof`

  Calls for the same `route_key` (typically `app_block.id`) are routed via Rendezvous hashing
  (Highest Random Weight) to keep compiled V8 bytecode and tenant isolates warm, overflowing to
  the #2/#3 runner when #1 is saturated or disconnects.
  """

  use GenServer

  require Logger

  alias Backend.Functions.Runner

  @share 16
  @default_max_actions_per_workspace 4
  # Actions over the limit wait this long for one to end, and so many at most.
  @action_wait_ms 5_000
  @max_waiting_actions 20
  @dns_refresh_ms 5_000
  @checkout_timeout_ms 30_000
  @held {__MODULE__, :held}

  def child_spec(_opts) do
    %{
      id: __MODULE__,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [
             {DynamicSupervisor,
              strategy: :one_for_one,
              name: Backend.Functions.RunnerSupervisor,
              max_restarts: 20,
              max_seconds: 5},
             %{id: :pool, start: {GenServer, :start_link, [__MODULE__, nil, [name: __MODULE__]]}}
           ],
           [strategy: :one_for_one, name: Backend.Functions.Supervisor]
         ]}
    }
  end

  @doc "Rendezvous (Highest Random Weight) ordering of `node_ids` for `route_key`."
  def rank_nodes(node_ids, route_key) when is_list(node_ids) do
    key_str = to_string(route_key || "")

    node_ids
    |> Enum.sort_by(fn id -> :crypto.hash(:sha256, "#{key_str}:#{id}") end, :desc)
  end

  @doc "Parses a runner URL (`unix:///path`, `tcp://host:port`, or `host:port`)."
  def parse_endpoint("unix://" <> path) when path != "", do: {:unix, path}

  def parse_endpoint(raw) when is_binary(raw) do
    cleaned = raw |> String.trim() |> String.replace_prefix("tcp://", "")

    case String.split(cleaned, ":") do
      [host, port_str] ->
        case Integer.parse(port_str) do
          {port, ""} when port > 0 and port <= 65_535 -> {:tcp, host, port}
          _ -> raise ArgumentError, "invalid runner endpoint port in #{inspect(raw)}"
        end

      _ ->
        raise ArgumentError,
              "invalid runner endpoint #{inspect(raw)}; expected unix:///path or tcp://host:port"
    end
  end

  @doc "Currently healthy runner node IDs."
  def healthy_nodes do
    GenServer.call(__MODULE__, :healthy_nodes)
  end

  @doc "Whether any healthy runner node exists outside `exclude_ids`."
  def has_alternate_node?(exclude_ids) when is_list(exclude_ids) do
    excluded = MapSet.new(exclude_ids)
    Enum.any?(healthy_nodes(), &(not MapSet.member?(excluded, &1)))
  end

  @doc "Total per-Phoenix-node worker capacity across currently healthy runner nodes."
  def count do
    GenServer.call(__MODULE__, :count)
  end

  @doc "How many calls run now and how many can: `%{busy:, capacity:}`."
  def usage, do: GenServer.call(__MODULE__, :usage)

  @doc "Borrows a runner for `workspace_key`, consistently hashed by `route_key`."
  def with_runner(workspace_key, route_key, fun) when is_function(fun, 1) do
    with_runner(workspace_key, route_key, [], fun)
  end

  @doc "Borrows a runner excluding `exclude_ids` (used for 1-shot retry on #2 Rendezvous runner)."
  def with_runner(workspace_key, route_key, exclude_ids, fun) when is_function(fun, 1) do
    case Process.get(@held) do
      nil ->
        borrow(workspace_key, route_key, exclude_ids, fun)

      {runner, node_id, lease_ref} ->
        if node_id in exclude_ids do
          # Release the failed node's lease before borrowing an alternate node so we never
          # double-count workspace leases.
          GenServer.cast(__MODULE__, {:checkin, lease_ref})
          Process.delete(@held)
          borrow(workspace_key, route_key, exclude_ids, fun)
        else
          fun.(runner)
        end
    end
  end

  @doc """
  Like `with_runner/3`, but caps concurrent actions per workspace so slow outbound HTTP calls
  cannot starve fast queries and mutations in the same workspace. Those over the limit wait their
  turn for a moment (`@action_wait_ms`); it's refused when none ends, or too many wait already.
  """
  def with_action_runner(workspace_key, route_key, fun) when is_function(fun, 1) do
    case acquire_action_slot(workspace_key) do
      {:ok, token} ->
        try do
          with_runner(workspace_key, route_key, [], fun)
        after
          GenServer.cast(__MODULE__, {:release_action_slot, token})
        end

      {:error, _reason} ->
        {:error, "Too many concurrent actions running for this workspace; try again shortly"}
    end
  end

  # The pool ends the wait, not the call: a slot given to a call that gave up would stay taken.
  defp acquire_action_slot(workspace_key) do
    limit = resolve_action_limit(workspace_key)
    wait_ms = functions_config()[:action_wait_ms] || @action_wait_ms
    started = System.monotonic_time()

    answer =
      Backend.Monitoring.span("wait for action slot", fn ->
        GenServer.call(
          __MODULE__,
          {:acquire_action_slot, workspace_key, limit, wait_ms},
          :infinity
        )
      end)

    result =
      case answer do
        {:ok, _token} -> "started"
        {:error, reason} -> Atom.to_string(reason)
      end

    :telemetry.execute(
      [:backend, :functions, :action_wait],
      %{duration: System.monotonic_time() - started},
      %{result: result}
    )

    if result != "started" do
      Logger.warning("app action refused, too many at once: #{result}",
        workspace_id: workspace_key
      )
    end

    answer
  end

  defp functions_config, do: Application.get_env(:backend, Backend.Functions, [])

  @doc "Returns the node ID of the currently borrowed runner (for retry exclusion), or `nil`."
  def current_node_id do
    case Process.get(@held) do
      {_runner, node_id, _lease_ref} -> node_id
      _ -> nil
    end
  end

  defp resolve_action_limit(key) do
    case functions_config()[:max_actions_per_workspace] do
      n when is_integer(n) ->
        n

      _ ->
        if is_binary(key) do
          Backend.Limits.get(key, :max_concurrent_actions) || :unlimited
        else
          @default_max_actions_per_workspace
        end
    end
  end

  defp borrow(workspace_key, route_key, exclude_ids, fun) do
    started = System.monotonic_time()

    checkout =
      Backend.Monitoring.span("wait for runner", fn ->
        try do
          GenServer.call(
            __MODULE__,
            {:checkout, workspace_key, route_key, exclude_ids},
            @checkout_timeout_ms
          )
        catch
          :exit, {:timeout, _} -> :timeout
        end
      end)

    :telemetry.execute(
      [:backend, :functions, :runner_wait],
      %{duration: System.monotonic_time() - started},
      %{}
    )

    case checkout do
      {:ok, runner, node_id, lease_ref} ->
        prev = Process.get(@held)
        Process.put(@held, {runner, node_id, lease_ref})

        try do
          fun.(runner)
        after
          current = Process.get(@held)
          if prev, do: Process.put(@held, prev), else: Process.delete(@held)

          # Only check in if an inner exclude-retry didn't already release this lease.
          if match?({_, _, ^lease_ref}, current) do
            GenServer.cast(__MODULE__, {:checkin, lease_ref})
          end
        end

      :no_alternate ->
        {:error, :no_alternate_runner}

      :timeout ->
        {:error, :checkout_timeout}

      :none ->
        raise "No function runner available: start function-runner or build it (cargo build --release)"
    end
  end

  ## GenServer implementation

  @impl true
  def init(nil) do
    cfg = Application.get_env(:backend, Backend.Functions, [])
    urls = normalize_urls(cfg)
    dns = normalize_dns(cfg[:dns])
    token = cfg[:token]
    runner_bin = cfg[:runner]

    {managed_port, managed_sock, initial_urls} =
      cond do
        urls != [] or not is_nil(dns) ->
          {nil, nil, urls}

        Keyword.get(cfg, :managed_socket, true) and is_binary(runner_bin) and
            File.exists?(runner_bin) ->
          start_managed_daemon(runner_bin, token)

        true ->
          Logger.warning("No function runner configured or built at #{inspect(runner_bin)}")
          {nil, nil, []}
      end

    state = %{
      configured?: initial_urls != [] or not is_nil(dns),
      static_urls: initial_urls,
      dns: dns,
      dns_resolving?: false,
      token: token,
      managed_port: managed_port,
      managed_sock: managed_sock,
      # node_id => %{pid, mon_ref, endpoint, healthy?, capacity, inflight}
      nodes: %{},
      # mon_ref => node_id (for monitoring Runner GenServer crashes)
      runner_monitors: %{},
      # lease_ref => {node_id, borrower_pid, monitor_ref, workspace_key}
      leases: %{},
      # workspace_key => active call count
      using: %{},
      # workspace_key => queue of {from, route_key, exclude_ids}
      waiting: %{},
      turns: :queue.new(),
      action_slots: %{},
      action_using: %{},
      # workspace_key => actions waiting for a slot, first come first
      action_waiting: %{}
    }

    state = reconcile_endpoints(state, static_endpoint_map(initial_urls))

    if dns do
      send(self(), :refresh_dns)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:healthy_nodes, _from, state) do
    ids = for {id, node} <- state.nodes, node.healthy?, do: id
    {:reply, Enum.sort(ids), state}
  end

  def handle_call(:usage, _from, state) do
    {:reply, %{busy: map_size(state.leases), capacity: total_capacity(state)}, state}
  end

  def handle_call(:count, _from, state) do
    {:reply, total_capacity(state), state}
  end

  def handle_call({:acquire_action_slot, key, limit, wait_ms}, {pid, _tag} = from, state) do
    waiting = Map.get(state.action_waiting, key, [])
    free? = waiting == [] and action_slot_free?(state, key, limit)

    if not free? and length(waiting) >= @max_waiting_actions do
      {:reply, {:error, :queue_full}, state}
    else
      token = make_ref()

      action = %{
        token: token,
        from: from,
        monitor: Process.monitor(pid),
        limit: limit,
        timer:
          if(not free?, do: Process.send_after(self(), {:action_wait_over, key, token}, wait_ms))
      }

      if free?,
        do: {:noreply, grant_action_slot(state, key, action)},
        else: {:noreply, put_waiting_actions(state, key, waiting ++ [action])}
    end
  end

  def handle_call({:checkout, workspace_key, route_key, exclude_ids}, from, state) do
    cond do
      not state.configured? ->
        {:reply, :none, state}

      exclude_ids != [] and not has_eligible_node_configured?(state, exclude_ids) ->
        {:reply, :no_alternate, state}

      Map.get(state.using, workspace_key, 0) < workspace_share(state) ->
        case pick_available_node(state, route_key, exclude_ids) do
          {:ok, node_id, pid} ->
            {lease_ref, state} = grant_lease(state, node_id, from, workspace_key)
            {:reply, {:ok, pid, node_id, lease_ref}, state}

          :none ->
            {:noreply, enqueue_waiter(state, workspace_key, {from, route_key, exclude_ids})}
        end

      true ->
        {:noreply, enqueue_waiter(state, workspace_key, {from, route_key, exclude_ids})}
    end
  end

  @impl true
  def handle_cast({:node_up, node_id, pid, capacity}, state) do
    state =
      case Map.get(state.nodes, node_id) do
        nil ->
          state

        node ->
          state = demonitor_runner(state, node.mon_ref)
          mon_ref = Process.monitor(pid)

          updated_node = %{
            node
            | pid: pid,
              mon_ref: mon_ref,
              healthy?: true,
              capacity: capacity
          }

          %{
            state
            | nodes: Map.put(state.nodes, node_id, updated_node),
              runner_monitors: Map.put(state.runner_monitors, mon_ref, node_id)
          }
      end

    {:noreply, dispatch_waiters(state)}
  end

  def handle_cast({:node_down, node_id}, state) do
    state = mark_node_down(state, node_id)
    {:noreply, dispatch_waiters(state)}
  end

  def handle_cast({:release_action_slot, token}, state) do
    {:noreply, release_action_token(state, token)}
  end

  def handle_cast({:checkin, lease_ref}, state) do
    state = release_lease(state, lease_ref)
    {:noreply, dispatch_waiters(state)}
  end

  @impl true
  def handle_info({:action_wait_over, key, token}, state) do
    {over, waiting} =
      state.action_waiting |> Map.get(key, []) |> Enum.split_with(&(&1.token == token))

    # None when it got a slot as its time ran out.
    for action <- over do
      Process.demonitor(action.monitor, [:flush])
      GenServer.reply(action.from, {:error, :timed_out})
    end

    {:noreply, put_waiting_actions(state, key, waiting)}
  end

  def handle_info(:refresh_dns, %{dns: {host, port}, dns_resolving?: false} = state) do
    pool = self()

    Task.start(fn ->
      result = resolve_dns_endpoints(host, port)
      send(pool, {:dns_resolved, result})
    end)

    {:noreply, %{state | dns_resolving?: true}}
  end

  def handle_info(:refresh_dns, state), do: {:noreply, state}

  def handle_info({:dns_resolved, {:ok, endpoints}}, %{dns: {_host, _port}} = state)
      when map_size(endpoints) > 0 do
    desired = Map.merge(static_endpoint_map(state.static_urls), endpoints)
    state = reconcile_endpoints(%{state | dns_resolving?: false}, desired)
    Process.send_after(self(), :refresh_dns, @dns_refresh_ms)
    {:noreply, state}
  end

  def handle_info({:dns_resolved, other}, %{dns: {host, _port}} = state) do
    Logger.warning(
      "DNS refresh for function-runner #{host} returned #{inspect(other)}; keeping last known-good runner endpoints"
    )

    Process.send_after(self(), :refresh_dns, @dns_refresh_ms)
    {:noreply, %{state | dns_resolving?: false}}
  end

  def handle_info({:DOWN, mon, :process, pid, reason}, state) do
    case Map.pop(state.runner_monitors, mon) do
      {node_id, runner_monitors} when is_binary(node_id) ->
        Logger.warning("function-runner connection #{node_id} exited: #{inspect(reason)}")
        state = %{state | runner_monitors: runner_monitors} |> mark_node_down(node_id)
        {:noreply, dispatch_waiters(state)}

      {nil, _} ->
        # Release any runner leases held by a crashed borrower.
        {gone, _kept} =
          Map.split_with(state.leases, fn {_lease, {_node_id, borrower, _mon, _ws}} ->
            borrower == pid
          end)

        state =
          Enum.reduce(Map.keys(gone), state, fn lease_ref, acc ->
            release_lease(acc, lease_ref)
          end)

        state = state |> drop_waiting_actions(pid) |> release_action_slots_for_pid(pid)
        {:noreply, dispatch_waiters(state)}
    end
  end

  def handle_info({_port, {:data, _data}}, state), do: {:noreply, state}

  def handle_info({port, {:exit_status, status}}, %{managed_port: port} = state) do
    Logger.warning("Managed function-runner exited with status #{status}")
    {:noreply, %{state | managed_port: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.managed_port do
      try do
        Port.close(state.managed_port)
      catch
        _, _ -> :ok
      end
    end

    if is_binary(state.managed_sock), do: File.rm(state.managed_sock)
    :ok
  end

  ## Selection & queuing

  defp effective_capacity(raw_capacity) do
    nodes =
      Application.get_env(:backend, Backend.Functions, [])[:cluster_nodes] ||
        length(Node.list()) + 1

    max(div(raw_capacity, max(nodes, 1)), 1)
  end

  defp total_capacity(state) do
    Enum.reduce(state.nodes, 0, fn
      {_id, %{healthy?: true, capacity: cap}}, acc -> acc + effective_capacity(cap)
      _, acc -> acc
    end)
  end

  defp workspace_share(state) do
    total_capacity(state) |> div(2) |> min(@share) |> max(1)
  end

  defp has_eligible_node_configured?(state, exclude_ids) do
    excluded = MapSet.new(exclude_ids || [])
    Enum.any?(state.nodes, fn {id, _node} -> not MapSet.member?(excluded, id) end)
  end

  defp pick_available_node(state, route_key, exclude_ids) do
    excluded = MapSet.new(exclude_ids || [])

    healthy =
      for {id, node} <- state.nodes,
          node.healthy? and is_pid(node.pid) and Process.alive?(node.pid) and
            node.inflight < effective_capacity(node.capacity) and
            not MapSet.member?(excluded, id),
          do: id

    case rank_nodes(healthy, route_key) do
      [chosen | _] -> {:ok, chosen, state.nodes[chosen].pid}
      [] -> :none
    end
  end

  defp mark_node_down(state, node_id) do
    case Map.get(state.nodes, node_id) do
      nil -> state
      node -> put_in(state.nodes[node_id], %{node | healthy?: false})
    end
  end

  defp demonitor_runner(state, nil), do: state

  defp demonitor_runner(state, mon_ref) do
    Process.demonitor(mon_ref, [:flush])
    %{state | runner_monitors: Map.delete(state.runner_monitors, mon_ref)}
  end

  defp grant_lease(state, node_id, {pid, _tag}, workspace_key) do
    lease_ref = make_ref()
    mon = Process.monitor(pid)

    state = %{
      state
      | nodes: Map.update!(state.nodes, node_id, fn n -> %{n | inflight: n.inflight + 1} end),
        leases: Map.put(state.leases, lease_ref, {node_id, pid, mon, workspace_key}),
        using: Map.update(state.using, workspace_key, 1, &(&1 + 1))
    }

    {lease_ref, state}
  end

  defp release_lease(state, lease_ref) do
    case Map.pop(state.leases, lease_ref) do
      {{node_id, _pid, mon, workspace_key}, leases} ->
        Process.demonitor(mon, [:flush])

        nodes =
          case Map.get(state.nodes, node_id) do
            nil -> state.nodes
            n -> Map.put(state.nodes, node_id, %{n | inflight: max(n.inflight - 1, 0)})
          end

        using =
          case Map.get(state.using, workspace_key, 0) do
            n when n <= 1 -> Map.delete(state.using, workspace_key)
            n -> Map.put(state.using, workspace_key, n - 1)
          end

        %{state | nodes: nodes, leases: leases, using: using}

      {nil, _} ->
        state
    end
  end

  defp enqueue_waiter(state, workspace_key, waiter) do
    case state.waiting do
      %{^workspace_key => queue} ->
        %{state | waiting: Map.put(state.waiting, workspace_key, :queue.in(waiter, queue))}

      _ ->
        %{
          state
          | waiting: Map.put(state.waiting, workspace_key, :queue.from_list([waiter])),
            turns: :queue.in(workspace_key, state.turns)
        }
    end
  end

  defp dispatch_waiters(state), do: dispatch_waiters(state, :queue.len(state.turns))
  defp dispatch_waiters(state, 0), do: state

  defp dispatch_waiters(state, left) do
    {{:value, key}, turns} = :queue.out(state.turns)
    queue = Map.fetch!(state.waiting, key)

    if Map.get(state.using, key, 0) < workspace_share(state) do
      {{:value, {from = {pid, _tag}, route_key, exclude_ids}}, rest_q} = :queue.out(queue)

      cond do
        not Process.alive?(pid) ->
          state = update_wait_queue(state, key, rest_q, turns)
          dispatch_waiters(state, :queue.len(state.turns))

        exclude_ids != [] and not has_eligible_node_configured?(state, exclude_ids) ->
          state = update_wait_queue(state, key, rest_q, turns)
          GenServer.reply(from, :no_alternate)
          dispatch_waiters(state, :queue.len(state.turns))

        true ->
          case pick_available_node(state, route_key, exclude_ids) do
            {:ok, node_id, runner_pid} ->
              state = update_wait_queue(state, key, rest_q, turns)
              {lease_ref, state} = grant_lease(state, node_id, from, key)
              GenServer.reply(from, {:ok, runner_pid, node_id, lease_ref})
              dispatch_waiters(state, :queue.len(state.turns))

            :none ->
              dispatch_waiters(%{state | turns: :queue.in(key, turns)}, left - 1)
          end
      end
    else
      dispatch_waiters(%{state | turns: :queue.in(key, turns)}, left - 1)
    end
  end

  defp update_wait_queue(state, key, rest_q, turns) do
    if :queue.is_empty(rest_q) do
      %{state | waiting: Map.delete(state.waiting, key), turns: turns}
    else
      %{state | waiting: Map.put(state.waiting, key, rest_q), turns: :queue.in(key, turns)}
    end
  end

  ## Discovery & daemon lifecycle

  defp static_endpoint_map(urls) do
    Map.new(urls, fn raw -> {raw, parse_endpoint(raw)} end)
  end

  @doc false
  def resolve_dns_endpoints(host, port) do
    char_host = String.to_charlist(host)

    addrs =
      case :inet.getaddrs(char_host, :inet) do
        {:ok, list} when list != [] ->
          {:ok, list}

        _ ->
          case :inet.getaddrs(char_host, :inet6) do
            {:ok, list} when list != [] -> {:ok, list}
            {:ok, []} -> {:error, :empty}
            {:error, reason} -> {:error, reason}
          end
      end

    case addrs do
      {:ok, list} ->
        endpoints =
          Map.new(list, fn ip ->
            ip_str = :inet.ntoa(ip) |> List.to_string()
            {"tcp://#{ip_str}:#{port}", {:tcp, ip, port}}
          end)

        {:ok, endpoints}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reconcile_endpoints(state, desired) do
    # Remove endpoints that disappeared from DNS.
    state =
      Enum.reduce(Map.keys(state.nodes), state, fn id, acc ->
        if Map.has_key?(desired, id) do
          acc
        else
          node = acc.nodes[id]
          acc = demonitor_runner(acc, node.mon_ref)

          if is_pid(node.pid) and Process.alive?(node.pid) do
            _ = DynamicSupervisor.terminate_child(Backend.Functions.RunnerSupervisor, node.pid)
          end

          %{acc | nodes: Map.delete(acc.nodes, id)}
        end
      end)

    # Start Runner connections for any new endpoints.
    Enum.reduce(desired, state, fn {id, endpoint}, acc ->
      if Map.has_key?(acc.nodes, id) do
        acc
      else
        case DynamicSupervisor.start_child(
               Backend.Functions.RunnerSupervisor,
               {Runner, [id: id, endpoint: endpoint, token: acc.token, pool: __MODULE__]}
             ) do
          {:ok, pid} ->
            mon_ref = Process.monitor(pid)

            node = %{
              pid: pid,
              mon_ref: mon_ref,
              endpoint: endpoint,
              healthy?: false,
              capacity: 16,
              inflight: 0
            }

            %{
              acc
              | nodes: Map.put(acc.nodes, id, node),
                runner_monitors: Map.put(acc.runner_monitors, mon_ref, id)
            }

          {:error, reason} ->
            Logger.warning("Failed to start runner connection #{id}: #{inspect(reason)}")
            acc
        end
      end
    end)
  end

  defp start_managed_daemon(runner_bin, token) do
    sock_path =
      Path.join(
        System.tmp_dir!(),
        "n-runner-#{System.pid()}-#{System.unique_integer([:positive])}.sock"
      )

    File.rm(sock_path)

    workers =
      Application.get_env(:backend, Backend.Functions, [])[:runners] ||
        max(System.schedulers_online() * 2, 16)

    args =
      [
        "--listen",
        "unix://#{sock_path}",
        "--workers",
        Integer.to_string(workers),
        "--exit-on-stdin-eof"
      ] ++
        if(is_binary(token) and token != "", do: ["--token", token], else: [])

    # Pass an empty env list so even the test/local fallback daemon inherits zero backend secrets.
    port =
      Port.open({:spawn_executable, runner_bin}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, args},
        {:env, []}
      ])

    {port, sock_path, ["unix://#{sock_path}"]}
  end

  defp normalize_urls(cfg) do
    cond do
      is_list(cfg[:urls]) ->
        cfg[:urls] |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

      is_binary(cfg[:url]) and String.trim(cfg[:url]) != "" ->
        [String.trim(cfg[:url])]

      true ->
        []
    end
  end

  defp normalize_dns(nil), do: nil
  defp normalize_dns(""), do: nil

  defp normalize_dns(raw) when is_binary(raw) do
    case String.split(String.trim(raw), ":") do
      [host, port_str] when host != "" ->
        case Integer.parse(port_str) do
          {port, ""} when port > 0 and port <= 65_535 -> {host, port}
          _ -> raise ArgumentError, "invalid FUNCTION_RUNNER_DNS #{inspect(raw)}"
        end

      [host] when host != "" ->
        {host, 9090}

      _ ->
        raise ArgumentError, "invalid FUNCTION_RUNNER_DNS #{inspect(raw)}"
    end
  end

  defp release_action_token(state, token) do
    case Map.pop(state.action_slots, token) do
      {{_pid, monitor, key}, slots} ->
        Process.demonitor(monitor, [:flush])
        %{state | action_slots: slots} |> decrement_action_using(key) |> next_actions(key)

      {nil, _slots} ->
        state
    end
  end

  defp action_slot_free?(state, key, requested_limit) do
    cap = max(workspace_share(state) - 1, 1)

    limit =
      case requested_limit do
        :unlimited -> cap
        n when is_integer(n) -> n |> min(cap) |> max(1)
        _ -> @default_max_actions_per_workspace |> min(cap) |> max(1)
      end

    Map.get(state.action_using, key, 0) < limit
  end

  defp grant_action_slot(state, key, %{from: {pid, _tag}} = action) do
    if action.timer, do: Process.cancel_timer(action.timer)
    GenServer.reply(action.from, {:ok, action.token})

    %{
      state
      | action_slots: Map.put(state.action_slots, action.token, {pid, action.monitor, key}),
        action_using: Map.update(state.action_using, key, 1, &(&1 + 1))
    }
  end

  # Those waiting whose turn it is.
  defp next_actions(state, key) do
    with [action | waiting] <- Map.get(state.action_waiting, key, []),
         true <- action_slot_free?(state, key, action.limit) do
      state
      |> put_waiting_actions(key, waiting)
      |> grant_action_slot(key, action)
      |> next_actions(key)
    else
      _ -> state
    end
  end

  defp put_waiting_actions(state, key, []),
    do: %{state | action_waiting: Map.delete(state.action_waiting, key)}

  defp put_waiting_actions(state, key, waiting),
    do: %{state | action_waiting: Map.put(state.action_waiting, key, waiting)}

  # Of a caller that is gone.
  defp drop_waiting_actions(state, pid) do
    Enum.reduce(state.action_waiting, state, fn {key, waiting}, state ->
      {gone, kept} = Enum.split_with(waiting, fn %{from: {caller, _tag}} -> caller == pid end)
      for %{timer: timer} <- gone, do: Process.cancel_timer(timer)
      if gone == [], do: state, else: put_waiting_actions(state, key, kept)
    end)
  end

  defp release_action_slots_for_pid(state, pid) do
    tokens =
      for {token, {owner_pid, _mon, _key}} <- state.action_slots, owner_pid == pid, do: token

    Enum.reduce(tokens, state, &release_action_token(&2, &1))
  end

  defp decrement_action_using(state, key) do
    using =
      case Map.get(state.action_using, key, 0) do
        n when n <= 1 -> Map.delete(state.action_using, key)
        n -> Map.put(state.action_using, key, n - 1)
      end

    %{state | action_using: using}
  end
end
