defmodule BackendWeb.SocketTransfer do
  @moduledoc """
  Measures what a socket sends and receives, by event (`[:backend, :socket, :sent | :received]`).

  `use` it after `Phoenix.Socket`, with `BackendWeb.SocketTransfer.Serializer` or
  `GzipSerializer` as the socket's serializer. A broadcast is encoded once for everyone it goes to,
  so messages are counted in the process of each connection as they leave; the serializer hands
  their event on to there.
  """

  # Clients choose what they send: only these are labels, anything else is `other`.
  @received BackendWeb.EditingRequests.events() ++
              ~w(phx_join heartbeat pages:keep query:subscribe query:unsubscribe query:sync) ++
              ~w(fn:mutation fn:action cursor client:activity)

  defmacro __using__(_opts) do
    quote do
      defoverridable handle_in: 2, handle_info: 2

      def handle_in(message, state), do: BackendWeb.SocketTransfer.sent(super(message, state))
      def handle_info(message, state), do: BackendWeb.SocketTransfer.sent(super(message, state))
    end
  end

  @doc false
  def sent({:push, message, state}), do: {:push, count(message), state}
  def sent({:reply, status, message, state}), do: {:reply, status, count(message), state}
  def sent(result), do: result

  defp count({{opcode, event, bytes}, data}) do
    execute(:sent, event, bytes)
    {opcode, data}
  end

  # From a client using Phoenix's first serializer.
  defp count({_opcode, data} = message) do
    execute(:sent, "other", IO.iodata_length(data))
    message
  end

  @doc false
  def received(event, bytes),
    do: execute(:received, if(event in @received, do: event, else: "other"), bytes)

  defp execute(direction, event, bytes) do
    :telemetry.execute([:backend, :socket, direction], %{bytes: bytes}, %{event: event})
  end

  @doc "The replies this process sends from now on answer `event`."
  def answering(event), do: Process.put(__MODULE__, event)

  @doc false
  def answered, do: Process.get(__MODULE__, "other replies")

  defmodule Serializer do
    @moduledoc false
    # Phoenix's own, with `{opcode, event, bytes}` in place of the opcode.
    @behaviour Phoenix.Socket.Serializer

    alias BackendWeb.SocketTransfer
    alias Phoenix.Socket.{Broadcast, Message, Reply}
    alias Phoenix.Socket.V2.JSONSerializer

    @impl true
    def fastlane!(%Broadcast{} = broadcast),
      do: broadcast |> JSONSerializer.fastlane!() |> label(event(broadcast))

    @impl true
    def encode!(message), do: message |> JSONSerializer.encode!() |> label(event(message))

    @impl true
    def decode!(raw, opts) do
      message = JSONSerializer.decode!(raw, opts)
      SocketTransfer.received(message.event, IO.iodata_length(raw))
      message
    end

    defp label({:socket_push, opcode, data}, event),
      do: {:socket_push, {opcode, event, IO.iodata_length(data)}, data}

    # The workspace's events all come as `event`, with a type.
    defp event(%Message{event: "event", payload: %{type: type}}), do: to_string(type)
    defp event(%Reply{topic: "phoenix"}), do: "heartbeat"
    defp event(%Reply{ref: ref, join_ref: ref}), do: "phx_join"
    defp event(%Reply{}), do: SocketTransfer.answered()
    defp event(%{event: event}), do: event
  end

  defmodule GzipSerializer do
    @moduledoc """
    `Serializer` for clients that can unpack: messages from 1 KB on are sent gzipped, as binary
    messages, and counted as such.

    Not the WebSocket's own compression (`compress: true`): that keeps about 240 KB per connection,
    compresses a broadcast again for each, lets the size of a message tell what was in those
    before it, and Bandit closes the connection when a client sends something very repetitive.
    """
    @behaviour Phoenix.Socket.Serializer

    alias BackendWeb.SocketTransfer.Serializer

    @min_bytes 1024

    @impl true
    def fastlane!(broadcast), do: broadcast |> Serializer.fastlane!() |> gzip()

    @impl true
    def encode!(message), do: message |> Serializer.encode!() |> gzip()

    @impl true
    defdelegate decode!(raw, opts), to: Serializer

    defp gzip({:socket_push, {:text, event, bytes}, data}) when bytes >= @min_bytes do
      data = :zlib.gzip(data)
      {:socket_push, {:binary, event, byte_size(data)}, data}
    end

    defp gzip(push), do: push
  end
end
