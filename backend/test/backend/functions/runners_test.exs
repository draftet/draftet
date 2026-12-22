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
end
