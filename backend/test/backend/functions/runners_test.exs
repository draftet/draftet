defmodule Backend.Functions.RunnersTest do
  use ExUnit.Case

  alias Backend.Functions.Runners

  test "a workspace has at most 16 runners, and half of them; another's call doesn't wait for it" do
    share = Runners.count() |> div(2) |> min(16) |> max(1)
    parent = self()

    hold = fn key ->
      Task.async(fn ->
        Runners.with_runner(key, key, fn _runner ->
          send(parent, {:running, key, self()})
          receive do: (:done -> :ok)
        end)
      end)
    end

    busy = for _ <- 1..share, do: hold.(:busy)
    held = for _ <- 1..share, do: receive(do: ({:running, :busy, pid} -> pid))

    extra = hold.(:busy)
    refute_receive {:running, :busy, _}, 200

    other = hold.(:other)
    assert_receive {:running, :other, other_pid}, 1_000

    # A runner set free goes to the workspace's next call.
    send(hd(held), :done)
    assert_receive {:running, :busy, extra_pid}, 1_000

    for pid <- [extra_pid, other_pid | tl(held)], do: send(pid, :done)
    Task.await_many([extra, other | busy])
  end

  describe "actions over their workspace's limit" do
    setup do
      config = Application.get_env(:backend, Backend.Functions)
      on_exit(fn -> Application.put_env(:backend, Backend.Functions, config) end)
      test = self()
      id = make_ref()

      :telemetry.attach(
        id,
        [:backend, :functions, :action_wait],
        fn _event, _duration, %{result: result}, _config -> send(test, {:waited, result}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      %{
        limit: fn limit, wait_ms ->
          limits = [max_actions_per_workspace: limit, action_wait_ms: wait_ms]
          Application.put_env(:backend, Backend.Functions, Keyword.merge(config, limits))
        end
      }
    end

    defp action(key, name) do
      parent = self()

      Task.async(fn ->
        Runners.with_action_runner(key, key, fn _runner ->
          send(parent, {:running, name, self()})
          receive do: (:done -> name)
        end)
      end)
    end

    defp running(name) do
      assert_receive {:running, ^name, pid}, 1_000
      pid
    end

    defp waiting(key, count) do
      state = :sys.get_state(Runners)

      if length(Map.get(state.action_waiting, key, [])) != count do
        Process.sleep(5)
        waiting(key, count)
      end
    end

    # Nothing is left of them, or later actions would be refused for good.
    defp assert_none_left(key) do
      _ = Runners.count()
      state = :sys.get_state(Runners)
      refute Map.has_key?(state.action_waiting, key)
      refute Map.has_key?(state.action_using, key)
      assert state.action_slots == %{}
    end

    test "wait their turn, first come first; another workspace's don't wait", %{limit: limit} do
      limit.(1, 5_000)
      first = action(:wait, 1)
      first_pid = running(1)
      second = action(:wait, 2)
      waiting(:wait, 1)
      third = action(:wait, 3)
      waiting(:wait, 2)

      other = action(:elsewhere, :other)
      send(running(:other), :done)
      assert Task.await(other) == :other

      send(first_pid, :done)
      second_pid = running(2)
      refute_receive {:running, 3, _pid}, 100
      send(second_pid, :done)
      send(running(3), :done)
      assert Task.await_many([first, second, third]) == [1, 2, 3]
      for _ <- 1..4, do: assert_received({:waited, "started"})
      assert_none_left(:wait)
    end

    test "are refused when none ends in time, or too many wait", %{limit: limit} do
      limit.(1, 100)
      first = action(:refused, 1)
      first_pid = running(1)
      assert {:error, "Too many concurrent actions" <> _} = Task.await(action(:refused, 2))
      assert_received {:waited, "started"}
      assert_received {:waited, "timed_out"}

      limit.(1, 5_000)
      queue = for n <- 1..20, do: action(:refused, {:queued, n})
      waiting(:refused, 20)
      assert {:error, "Too many concurrent actions" <> _} = Task.await(action(:refused, 3))
      assert_received {:waited, "queue_full"}

      send(first_pid, :done)

      for _ <- 1..20 do
        assert_receive {:running, {:queued, _}, pid}, 1_000
        send(pid, :done)
      end

      Task.await_many([first | queue])
      assert_none_left(:refused)
    end

    test "don't keep a place when who called is gone", %{limit: limit} do
      limit.(1, 5_000)
      first = action(:gone, 1)
      first_pid = running(1)
      gone = action(:gone, 2)
      waiting(:gone, 1)
      third = action(:gone, 3)
      waiting(:gone, 2)

      Task.shutdown(gone, :brutal_kill)
      waiting(:gone, 1)
      # Also one that is running.
      Process.unlink(first.pid)
      Process.exit(first_pid, :kill)

      send(running(3), :done)
      assert Task.await(third) == 3
      assert_none_left(:gone)
    end
  end
end
