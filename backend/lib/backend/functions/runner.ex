defmodule Backend.Functions.Runner do
  @moduledoc """
  Persistent multiplexed connection to one standalone `function-runner` daemon over a Unix
  domain socket (`unix:///path/to.sock`) or TCP (`tcp://host:port`).

  Many calls run concurrently over a single socket, demultiplexed by integer `id`. JSON
  encoding and frame size checks happen in the caller process so one tenant's bad or oversized
  payload can never crash or disconnect the shared socket. When a runner has a bundle cache
  miss, it sends `{"id", "type": "need_bundle", "hash"}` and this client responds with
  `{"id", "type": "bundle", "hash", "source"}` only if `hash` matches the call's pinned hash.
  """

  use GenServer

  require Logger

  @heartbeat_ms 5_000
  @pong_timeout_ms 5_000
  @initial_backoff_ms 200
  @max_backoff_ms 3_000
  @connect_timeout_ms 3_000
  @max_frame_bytes 64 * 1024 * 1024

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc """
  Runs a single multiplexed call against `runner`, handling pull-on-miss `need_bundle` requests
  and batches of `calls` via `answer.(calls, state)`.

  Returns:
    * `{:ok, reply, state}`
    * `{:error, message, state}`
    * `{:disconnected, state}` when the runner socket drops mid-call
  """
  def call(runner, message, answer, state, opts \\ []) do
    call_id = System.unique_integer([:positive, :monotonic])
    expected_hash = Map.get(message, :hash) || Map.get(message, "hash")

    case encode_frame(Map.put(message, :id, call_id)) do
      {:error, reason} ->
        {:error, reason, state}

      {:ok, encoded_start} ->
        ref = make_ref()
        monitor = Process.monitor(runner)
        fetch_bundle = Keyword.get(opts, :fetch_bundle)

        deadline =
          case Keyword.get(opts, :timeout_ms, :infinity) do
            :infinity -> :infinity
            ms when is_integer(ms) and ms > 0 -> System.monotonic_time(:millisecond) + ms
          end

        start_result =
          try do
            GenServer.call(runner, {:start_call, call_id, encoded_start, self(), ref}, 10_000)
          catch
            :exit, _reason -> {:error, :disconnected}
          end

        case start_result do
          :ok ->
            try do
              loop(
                runner,
                call_id,
                expected_hash,
                ref,
                monitor,
                answer,
                fetch_bundle,
                state,
                deadline
              )
            after
              Process.demonitor(monitor, [:flush])
            end

          {:error, :disconnected} ->
            Process.demonitor(monitor, [:flush])
            {:disconnected, state}
        end
    end
  end

  defp loop(runner, call_id, expected_hash, ref, monitor, answer, fetch_bundle, state, deadline) do
    wait_ms = remaining_ms(deadline)

    receive do
      {^ref, {:need_bundle, hash}} ->
        reply =
          if is_binary(expected_hash) and hash != expected_hash do
            %{type: "error", message: "Unexpected bundle hash requested"}
          else
            resolve_bundle(fetch_bundle, hash)
          end

        case encode_frame(Map.put(reply, :id, call_id)) do
          {:ok, encoded} ->
            GenServer.cast(runner, {:send_frame, encoded})

            loop(
              runner,
              call_id,
              expected_hash,
              ref,
              monitor,
              answer,
              fetch_bundle,
              state,
              deadline
            )

          {:error, reason} ->
            GenServer.cast(runner, {:abort_call, call_id})
            {:error, reason, state}
        end

      {^ref, {:calls, calls}} ->
        if deadline != :infinity and remaining_ms(deadline) == 0 do
          GenServer.cast(runner, {:abort_call, call_id})
          {:error, "Action timed out", state}
        else
          case answer_calls(answer, calls, state) do
            {:ok, results, state} ->
              case encode_frame(%{id: call_id, type: "results", results: results}) do
                {:ok, encoded} ->
                  GenServer.cast(runner, {:send_frame, encoded})

                  loop(
                    runner,
                    call_id,
                    expected_hash,
                    ref,
                    monitor,
                    answer,
                    fetch_bundle,
                    state,
                    deadline
                  )

                {:error, reason} ->
                  err_frame =
                    Jason.encode!(%{
                      id: call_id,
                      type: "results",
                      results: List.duplicate(%{error: reason}, length(calls))
                    })

                  GenServer.cast(runner, {:send_frame, err_frame})
                  drain(runner, call_id, ref, monitor)
                  {:error, reason, state}
              end

            {:raised, kind, reason, stacktrace, count} ->
              abort_frame =
                Jason.encode!(%{
                  id: call_id,
                  type: "results",
                  results: List.duplicate(%{error: "Aborted"}, count)
                })

              GenServer.cast(runner, {:send_frame, abort_frame})
              drain(runner, call_id, ref, monitor)
              :erlang.raise(kind, reason, stacktrace)
          end
        end

      {^ref, :disconnected} ->
        {:disconnected, state}

      {^ref, %{"type" => "error", "message" => message}} ->
        {:error, message, state}

      {^ref, reply} ->
        {:ok, reply, state}

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        {:disconnected, state}
    after
      wait_ms ->
        GenServer.cast(runner, {:abort_call, call_id})
        {:error, "Action timed out", state}
    end
  end

  defp encode_frame(map) do
    case Jason.encode(map) do
      {:ok, bin} when byte_size(bin) <= @max_frame_bytes ->
        {:ok, bin}

      {:ok, _bin} ->
        {:error, "Runner payload exceeded 64 MiB frame limit"}

      {:error, _reason} ->
        {:error, "Failed to serialize runner payload"}
    end
  end

  defp resolve_bundle(nil, hash),
    do: %{type: "error", message: "No bundle loader configured for #{hash}"}

  defp resolve_bundle(fetch_bundle, hash) when is_function(fetch_bundle, 1) do
    case fetch_bundle.(hash) do
      {:ok, source} when is_binary(source) -> %{type: "bundle", hash: hash, source: source}
      {:error, reason} -> %{type: "error", message: "Bundle unavailable: #{inspect(reason)}"}
      _ -> %{type: "error", message: "Bundle #{hash} not found"}
    end
  end

  defp remaining_ms(:infinity), do: :infinity
  defp remaining_ms(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp answer_calls(answer, calls, state) do
    {results, state} = answer.(calls, state)
    {:ok, results, state}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__, length(calls)}
  end

  defp drain(runner, call_id, ref, monitor) do
    receive do
      {^ref, {:calls, calls}} ->
        frame =
          Jason.encode!(%{
            id: call_id,
            type: "results",
            results: List.duplicate(%{error: "Aborted"}, length(calls))
          })

        GenServer.cast(runner, {:send_frame, frame})
        drain(runner, call_id, ref, monitor)

      {^ref, {:need_bundle, _hash}} ->
        frame = Jason.encode!(%{id: call_id, type: "error", message: "Aborted"})
        GenServer.cast(runner, {:send_frame, frame})
        drain(runner, call_id, ref, monitor)

      {^ref, _reply} ->
        :ok

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        :ok
    after
      2_000 ->
        GenServer.cast(runner, {:abort_call, call_id})
        :ok
    end
  end

  ## GenServer callbacks

  @impl true
  def init(opts) do
    node_id = Keyword.fetch!(opts, :id)
    endpoint = Keyword.fetch!(opts, :endpoint)
    token = Keyword.get(opts, :token)
    pool = Keyword.get(opts, :pool, Backend.Functions.Runners)

    state = %{
      id: node_id,
      endpoint: endpoint,
      token: token,
      pool: pool,
      socket: nil,
      connected?: false,
      workers: 16,
      pending: %{},
      monitors: %{},
      backoff_ms: @initial_backoff_ms,
      ping_timer: nil,
      pong_timer: nil
    }

    send(self(), :connect)
    {:ok, state}
  end

  @impl true
  def handle_call(
        {:start_call, call_id, encoded_frame, caller_pid, ref},
        _from,
        %{connected?: true, socket: sock} = state
      )
      when is_binary(encoded_frame) do
    case :gen_tcp.send(sock, encoded_frame) do
      :ok ->
        mon = Process.monitor(caller_pid)

        state = %{
          state
          | pending: Map.put(state.pending, call_id, {caller_pid, ref, mon}),
            monitors: Map.put(state.monitors, mon, call_id)
        }

        {:reply, :ok, state}

      {:error, _reason} ->
        {:reply, {:error, :disconnected}, handle_disconnect(state)}
    end
  end

  def handle_call({:start_call, _call_id, _frame, _caller_pid, _ref}, _from, state) do
    {:reply, {:error, :disconnected}, state}
  end

  @impl true
  def handle_cast({:send_frame, encoded_frame}, %{connected?: true, socket: sock} = state)
      when is_binary(encoded_frame) do
    case :gen_tcp.send(sock, encoded_frame) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:noreply, handle_disconnect(state)}
    end
  end

  def handle_cast({:send_frame, _frame}, state), do: {:noreply, state}

  def handle_cast({:abort_call, call_id}, state) do
    state = drop_pending(state, call_id)

    if state.connected? and state.socket do
      _ = :gen_tcp.send(state.socket, Jason.encode!(%{id: call_id, type: "abort"}))
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(:connect, %{connected?: true} = state), do: {:noreply, state}

  def handle_info(:connect, state) do
    case connect_and_handshake(state.endpoint, state.token) do
      {:ok, sock, workers} ->
        :inet.setopts(sock, active: :once)
        ping_timer = Process.send_after(self(), :heartbeat, @heartbeat_ms)
        GenServer.cast(state.pool, {:node_up, state.id, self(), workers})

        {:noreply,
         %{
           state
           | socket: sock,
             connected?: true,
             workers: workers,
             backoff_ms: @initial_backoff_ms,
             ping_timer: ping_timer,
             pong_timer: nil
         }}

      {:error, reason} ->
        Logger.debug("function-runner #{state.id} connect failed: #{inspect(reason)}")
        Process.send_after(self(), :connect, state.backoff_ms)
        next_backoff = min(state.backoff_ms * 2, @max_backoff_ms)
        {:noreply, %{state | backoff_ms: next_backoff}}
    end
  end

  def handle_info(:heartbeat, %{connected?: true, socket: sock} = state) do
    case :gen_tcp.send(sock, ~s({"type":"ping"})) do
      :ok ->
        pong_timer = Process.send_after(self(), :pong_timeout, @pong_timeout_ms)
        {:noreply, %{state | ping_timer: nil, pong_timer: pong_timer}}

      {:error, _} ->
        {:noreply, handle_disconnect(state)}
    end
  end

  def handle_info(:heartbeat, state), do: {:noreply, state}

  def handle_info(:pong_timeout, %{connected?: true} = state) do
    Logger.warning("function-runner #{state.id} heartbeat timed out; reconnecting")
    {:noreply, handle_disconnect(state)}
  end

  def handle_info(:pong_timeout, state), do: {:noreply, state}

  def handle_info({:tcp, sock, data}, %{socket: sock} = state) do
    next_state =
      case Jason.decode(data) do
        {:ok, %{"type" => "pong"}} ->
          cancel_timer(state.pong_timer)
          ping_timer = Process.send_after(self(), :heartbeat, @heartbeat_ms)
          %{state | pong_timer: nil, ping_timer: ping_timer}

        {:ok, %{"id" => call_id, "type" => "need_bundle", "hash" => hash}} ->
          notify_pending(state, call_id, {:need_bundle, hash})
          state

        {:ok, %{"id" => call_id, "type" => "calls", "calls" => calls}} ->
          notify_pending(state, call_id, {:calls, calls})
          state

        {:ok, %{"id" => call_id} = reply} ->
          notify_pending(state, call_id, reply)
          drop_pending(state, call_id)

        {:ok, _other} ->
          state

        {:error, _reason} ->
          handle_disconnect(state)
      end

    if next_state.connected? and next_state.socket == sock do
      :inet.setopts(sock, active: :once)
    end

    {:noreply, next_state}
  end

  def handle_info({:tcp_closed, sock}, %{socket: sock} = state) do
    {:noreply, handle_disconnect(state)}
  end

  def handle_info({:tcp_error, sock, _reason}, %{socket: sock} = state) do
    {:noreply, handle_disconnect(state)}
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, mon) do
      {nil, _} ->
        {:noreply, state}

      {call_id, monitors} ->
        if state.connected? and state.socket do
          _ = :gen_tcp.send(state.socket, Jason.encode!(%{id: call_id, type: "abort"}))
        end

        {:noreply, %{state | monitors: monitors, pending: Map.delete(state.pending, call_id)}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.socket, do: :gen_tcp.close(state.socket)
    :ok
  end

  ## Helpers

  defp handle_disconnect(state) do
    cancel_timer(state.ping_timer)
    cancel_timer(state.pong_timer)
    if state.socket, do: :gen_tcp.close(state.socket)

    if state.connected? do
      GenServer.cast(state.pool, {:node_down, state.id})
    end

    for {_call_id, {pid, ref, mon}} <- state.pending do
      Process.demonitor(mon, [:flush])
      send(pid, {ref, :disconnected})
    end

    Process.send_after(self(), :connect, state.backoff_ms)

    %{
      state
      | socket: nil,
        connected?: false,
        pending: %{},
        monitors: %{},
        ping_timer: nil,
        pong_timer: nil,
        backoff_ms: min(state.backoff_ms * 2, @max_backoff_ms)
    }
  end

  defp notify_pending(state, call_id, msg) do
    case Map.get(state.pending, call_id) do
      {pid, ref, _mon} -> send(pid, {ref, msg})
      nil -> :ok
    end
  end

  defp drop_pending(state, call_id) do
    case Map.pop(state.pending, call_id) do
      {{_pid, _ref, mon}, pending} ->
        Process.demonitor(mon, [:flush])
        %{state | pending: pending, monitors: Map.delete(state.monitors, mon)}

      {nil, _} ->
        state
    end
  end

  defp connect_and_handshake(endpoint, token) do
    with {:ok, sock} <- open_socket(endpoint),
         hello =
           if(is_binary(token) and token != "",
             do: %{type: "hello", token: token},
             else: %{type: "hello"}
           ),
         {:ok, encoded_hello} <- Jason.encode(hello),
         :ok <- :gen_tcp.send(sock, encoded_hello),
         {:ok, data} <- :gen_tcp.recv(sock, 0, @connect_timeout_ms),
         {:ok, %{"type" => "hello_ok"} = ack} <- Jason.decode(data) do
      workers =
        case ack["workers"] do
          n when is_integer(n) and n > 0 -> n
          _ -> 16
        end

      {:ok, sock, workers}
    else
      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:handshake_failed, other}}
    end
  end

  defp open_socket({:unix, path}) do
    :gen_tcp.connect(
      {:local, String.to_charlist(path)},
      0,
      [:binary, packet: 4, active: false],
      @connect_timeout_ms
    )
  end

  defp open_socket({:tcp, host, port}) when is_binary(host) do
    :gen_tcp.connect(
      String.to_charlist(host),
      port,
      [:binary, packet: 4, active: false, nodelay: true],
      @connect_timeout_ms
    )
  end

  defp open_socket({:tcp, ip, port}) when is_tuple(ip) do
    :gen_tcp.connect(
      ip,
      port,
      [:binary, packet: 4, active: false, nodelay: true],
      @connect_timeout_ms
    )
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)
end
