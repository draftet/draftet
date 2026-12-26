defmodule BackendWeb.SocketTransferTest do
  use ExUnit.Case, async: true

  alias BackendWeb.{SocketRequest, SocketTransfer, UserSocket}
  alias BackendWeb.SocketTransfer.{GzipSerializer, Serializer}
  alias Phoenix.Socket.{Broadcast, Message, Reply}
  alias Phoenix.Socket.V2.JSONSerializer

  setup do
    test = self()
    id = make_ref()

    # Handlers hear of every process: only this test's own count.
    :telemetry.attach_many(
      id,
      [[:backend, :socket, :sent], [:backend, :socket, :received]],
      fn [_, _, direction], %{bytes: bytes}, %{event: event}, _config ->
        if self() == test, do: send(test, {direction, event, bytes})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp leave(push), do: UserSocket.handle_info(push, :state)

  test "a message leaves as Phoenix would send it, counted under its event" do
    message = %Message{topic: "workspace:1", event: "query:transition", payload: %{text: "é"}}
    {:socket_push, :text, data} = JSONSerializer.encode!(message)

    assert {:push, {:text, sent}, :state} = leave(Serializer.encode!(message))
    assert IO.iodata_to_binary(sent) == IO.iodata_to_binary(data)

    bytes = IO.iodata_length(data)
    assert_received {:sent, "query:transition", ^bytes}
  end

  test "a broadcast counts for each connection it goes to" do
    push = Serializer.fastlane!(%Broadcast{topic: "page:1", event: "table_changed", payload: %{}})
    refute_received {:sent, _, _}

    leave(push)
    leave(push)
    assert_received {:sent, "table_changed", bytes}
    assert_received {:sent, "table_changed", ^bytes}
  end

  test "larger messages leave gzipped for clients that can unpack, counted as sent" do
    payload = %{text: String.duplicate("é", 1000)}
    message = %Message{topic: "workspace:1", event: "query:transition", payload: payload}
    broadcast = %Broadcast{topic: "page:1", event: "table_changed", payload: payload}

    for {push, {:socket_push, :text, data}, event} <- [
          {GzipSerializer.encode!(message), JSONSerializer.encode!(message), "query:transition"},
          {GzipSerializer.fastlane!(broadcast), JSONSerializer.fastlane!(broadcast),
           "table_changed"}
        ] do
      assert {:push, {:binary, sent}, :state} = leave(push)
      assert :zlib.gunzip(sent) == IO.iodata_to_binary(data)

      bytes = byte_size(sent)
      assert bytes < IO.iodata_length(data)
      assert_received {:sent, ^event, ^bytes}
    end
  end

  test "small messages stay text for clients that can unpack" do
    message = %Message{topic: "workspace:1", event: "cursor", payload: %{}}
    assert GzipSerializer.encode!(message) == Serializer.encode!(message)
  end

  test "a client gets gzip only when it asks for the version with it" do
    {_, _, opts} = Enum.find(BackendWeb.Endpoint.__sockets__(), &(elem(&1, 0) == "/socket"))
    serializers = opts[:websocket][:serializer]

    pick = fn version ->
      Enum.find_value(serializers, fn {serializer, requirement} ->
        if Version.match?(version, requirement), do: serializer
      end)
    end

    assert pick.("2.0.0") == Serializer
    assert pick.("2.0.1") == GzipSerializer
  end

  test "workspace events count under their type, replies under what they answer" do
    leave(
      Serializer.encode!(%Message{topic: "w", event: "event", payload: %{type: "pages.changed"}})
    )

    assert_received {:sent, "pages.changed", _}

    join = %Reply{topic: "w", ref: "1", join_ref: "1", status: :ok, payload: %{}}
    leave(Serializer.encode!(join))
    assert_received {:sent, "phx_join", _}

    reply = %{join | ref: "2"}
    leave(Serializer.encode!(reply))
    assert_received {:sent, "other replies", _}

    SocketRequest.run("page:load", %{id: "u", workspace_id: "w"}, fn -> {:ok, %{}} end)
    leave(Serializer.encode!(reply))
    assert_received {:sent, "page:load", _}
  end

  test "what clients send counts under events there are" do
    raw = ~s(["1","2","w","page:load",{}])
    assert %Message{event: "page:load"} = Serializer.decode!(raw, opcode: :text)
    assert_received {:received, "page:load", 28}

    Serializer.decode!(~s(["1","2","w","made up",{}]), opcode: :text)
    assert_received {:received, "other", _}
  end

  test "a connection's reply to a heartbeat is counted" do
    socket = %Phoenix.Socket{serializer: Serializer, handler: UserSocket}
    state = {%{channels: %{}, max_parse_heap_size: :infinity}, socket}
    raw = ~s([null,"2","phoenix","heartbeat",{}])

    assert {:reply, :ok, {:text, _}, _} = UserSocket.handle_in({raw, opcode: :text}, state)
    assert_received {:received, "heartbeat", _}
    assert_received {:sent, "heartbeat", _}
    assert SocketTransfer.sent({:ok, state}) == {:ok, state}
  end
end
