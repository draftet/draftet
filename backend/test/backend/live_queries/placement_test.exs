defmodule Backend.LiveQueries.PlacementTest do
  # The node's own placement holds what `reserve/3` reserves.
  use ExUnit.Case

  alias Backend.LiveQueries.Placement

  @mib 1024 * 1024
  @settings %{receive_below: 0.6, moved_cooldown: 600_000}

  defp node_with(bytes, reserved \\ 0),
    do: %{bytes: bytes * @mib, reserved: reserved * @mib, limit: 512 * @mib}

  defp owner(name, bytes, moved_at \\ nil),
    do: %{pid: name, workspace_id: name, bytes: bytes * @mib, moved_at: moved_at}

  test "the largest workspace goes to the node with the most room that stays below its mark" do
    owners = [owner(:small, 10), owner(:big, 60)]
    nodes = %{a: node_with(200), b: node_with(100), c: node_with(300)}

    assert {:move, %{pid: :big}, :b} = Placement.plan(owners, nodes, 0, @settings)
  end

  test "a node that would end above its mark receives nothing; reserved room counts" do
    # 0.6 of 512 MiB is 307.2 MiB: 250 + 60 is past it, 240 + 60 isn't, unless 10 is reserved.
    assert :none = Placement.plan([owner(:big, 60)], %{a: node_with(250)}, 0, @settings)
    assert {:move, _, :a} = Placement.plan([owner(:big, 60)], %{a: node_with(240)}, 0, @settings)
    assert :none = Placement.plan([owner(:big, 60)], %{a: node_with(240, 10)}, 0, @settings)

    # What fits nowhere stays; a smaller one that fits goes instead.
    assert {:move, %{pid: :small}, :a} =
             Placement.plan(
               [owner(:big, 400), owner(:small, 20)],
               %{a: node_with(240)},
               0,
               @settings
             )
  end

  test "a workspace moved lately isn't moved again; one without results isn't moved" do
    nodes = %{a: node_with(0)}
    assert :none = Placement.plan([owner(:moved, 60, 1_000)], nodes, 100_000, @settings)
    assert {:move, _, :a} = Placement.plan([owner(:moved, 60, 1_000)], nodes, 700_000, @settings)
    assert :none = Placement.plan([owner(:empty, 0)], nodes, 0, @settings)
  end

  test "a node reserves room only while it would stay below its mark" do
    assert :ok = Placement.reserve(node(), "w1", 100 * @mib)
    assert :ok = Placement.reserve(node(), "w2", 200 * @mib)
    # 300 MiB reserved: 0.6 of 512 is 307.2, so 10 more doesn't fit.
    assert :full = Placement.reserve(node(), "w3", 10 * @mib)
  end
end
