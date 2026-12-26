defmodule Backend.Functions.TurnsTest do
  use ExUnit.Case

  alias Backend.Functions.Turns

  # A process that takes a turn, says so, and ends it when told.
  defp turn(name, keys, wait_ms \\ 5_000) do
    test = self()

    Task.async(fn ->
      answer = Turns.take(keys, wait_ms)
      send(test, {name, answer, self()})
      if answer == :ok, do: receive(do: (:done -> Turns.release()))
      answer
    end)
  end

  defp started(name) do
    assert_receive {^name, :ok, pid}, 1_000
    pid
  end

  defp waiting(count) do
    if length(:sys.get_state(Turns).waiting) != count do
      Process.sleep(5)
      waiting(count)
    end
  end

  # Nothing is left of them, or later calls would wait in vain.
  defp assert_none_left do
    assert :sys.get_state(Turns) == %{turns: %{}, waiting: []}
    assert :ets.tab2list(Turns) == []
  end

  test "for the same key come one after another, first come first; others don't wait" do
    a = {:row, "a"}
    first = turn(1, [a])
    first_pid = started(1)
    second = turn(2, [a])
    waiting(1)
    third = turn(3, [a])
    waiting(2)

    other = turn(:other, [{:row, "b"}])
    send(started(:other), :done)

    assert Turns.taken([a, {:row, "c"}]) == [a]
    send(first_pid, :done)
    second_pid = started(2)
    refute_receive {3, _answer, _pid}, 50
    send(second_pid, :done)
    send(started(3), :done)

    Task.await_many([first, second, third, other])
    assert_none_left()
  end

  test "for several keys start with all of them, and don't let later ones pass" do
    [a, b] = [{:row, "a"}, {:row, "b"}]
    first = turn(1, [a])
    first_pid = started(1)
    both = turn(:both, [b, a])
    waiting(1)
    # Free, but the one before it waits for it.
    last = turn(:last, [b])
    waiting(2)

    send(first_pid, :done)
    both_pid = started(:both)
    refute_receive {:last, _answer, _pid}, 50
    send(both_pid, :done)
    send(started(:last), :done)

    Task.await_many([first, both, last])
    assert_none_left()
  end

  test "taken again replace the one before, without waiting for oneself" do
    [a, b] = [{:row, "a"}, {:row, "b"}]
    assert Turns.take([a], 1_000) == :ok
    assert Turns.taken([a]) == []
    assert Turns.take([a, b], 1_000) == :ok
    Turns.release()
    assert_none_left()
  end

  test "are refused when they don't come in time, or too many wait" do
    [a, b] = [{:row, "a"}, {:row, "b"}]
    first = turn(1, [a])
    first_pid = started(1)

    late = turn(:late, [a, b], 100)
    waiting(1)
    # Waits only for the one that gives up.
    after_late = turn(:after_late, [b])
    assert Task.await(late) == {:error, :timed_out}
    send(started(:after_late), :done)
    Task.await(after_late)

    queue = for n <- 1..50, do: turn({:queued, n}, [a])
    waiting(50)
    assert Task.await(turn(:full, [a])) == {:error, :queue_full}
    # Another row's queue isn't full.
    other = turn(:other, [b])
    send(started(:other), :done)

    send(first_pid, :done)

    for _ <- 1..50 do
      assert_receive {{:queued, _n}, :ok, pid}, 1_000
      send(pid, :done)
    end

    Task.await_many([first, other | queue])
    assert_none_left()
  end

  test "end with their process, waiting or not" do
    a = {:row, "a"}
    first = turn(1, [a])
    first_pid = started(1)
    gone = turn(:gone, [a])
    waiting(1)
    third = turn(3, [a])
    waiting(2)

    Task.shutdown(gone, :brutal_kill)
    waiting(1)
    Process.unlink(first.pid)
    Process.exit(first_pid, :kill)

    send(started(3), :done)
    Task.await(third)
    assert_none_left()
  end
end
