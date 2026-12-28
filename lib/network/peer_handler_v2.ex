# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Network.PeerHandlerV2 do
  use GenServer
  use Network.Common
  alias Model.KademliaSql
  alias Network.{Common, PortCollection}
  alias Network.PortCollection.Port
  alias DiodeClient.{Object, Object.Server, Rlp, Rlpx, Wallet}

  # @hello 0
  # @response 1
  # @find_node 2
  # @find_value 3
  # @store 4
  # @publish 5
  @hello :hello
  @response :response
  @find_node :find_node
  @find_value :find_value
  @store :store

  @publish :publish
  @ping :ping
  @pong :pong
  @call :call
  @reply :reply

  defp log(state, msg), do: Common.log(__MODULE__, state, msg)

  def find_node, do: @find_node
  def find_value, do: @find_value
  def store, do: @store
  def publish, do: @publish
  def ping, do: @ping
  def pong, do: @pong
  def call, do: @call
  def reply, do: @reply

  def forward_message(device_id, payload, metadata) do
    GenServer.call(
      self(),
      {:call, "forward_message", %{device_id: device_id, payload: payload, metadata: metadata}}
    )
  end

  @doc """
  Forward message to a specific peer connection. Used by EdgeV2 when forwarding
  to a remote node. Returns :ok or {:error, reason}.
  """
  def forward_message(peer_pid, device_id, payload, metadata) when is_pid(peer_pid) do
    case GenServer.call(
           peer_pid,
           {:call, "forward_message",
            %{device_id: device_id, payload: payload, metadata: metadata}},
           30_000
         ) do
      %{result: _} -> :ok
      %{"result" => _} -> :ok
      %{error: reason} -> {:error, reason}
      %{"error" => reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  def do_init(state) do
    send_hello(
      Map.merge(state, %{
        calls: :queue.new(),
        last_send: nil,
        msg_count: 0,
        ports: %PortCollection{pid: self()},
        server: nil,
        stable: false,
        sender: spawn_link(__MODULE__, :sender_new, [self(), state.socket]),
        start_time: System.os_time(:second),
        pending_calls: %{}
      })
    )
  end

  def sender_new(parent, socket) do
    Process.monitor(parent)
    sender_loop(socket)
  end

  defp sender_loop(socket) do
    receive do
      {:DOWN, _ref, :process, _parent, _reason} ->
        :ok

      {:send, msg} ->
        case :ssl.send(socket, encode(msg)) do
          :ok -> sender_loop(socket)
          other -> Process.exit(self(), other)
        end
    end
  end

  def ssl_options(opts) do
    Common.default_ssl_options(opts)
    |> Keyword.put(:packet, 4)
  end

  def handle_cast({:rpc, call}, state) do
    calls = :queue.in({call, nil}, state.calls)
    ssl_send(%{state | calls: calls}, call)
  end

  def handle_cast(:stop, state) do
    log(state, "connection closed because of handshake anomaly.")
    {:stop, :normal, state}
  end

  def handle_cast({:pccb_portopen, %Port{ref: ref, portname: portname}, device_address}, state) do
    ssl_send(state, [:portopen, portname, ref, device_address])
  end

  def handle_cast({:pccb_portclose, %Port{ref: ref}}, state) do
    ssl_send(state, [:portclose, ref])
  end

  def handle_cast({:pccb_portsend, port, data}, state) do
    ssl_send(state, [:portsend, port.ref, data])
  end

  def handle_call({:rpc, call}, from, state) do
    calls = :queue.in({call, from}, state.calls)
    ssl_send(%{state | calls: calls}, call)
  end

  def handle_call({:call, method, params}, from, state) do
    id = :rand.uniform(1_000_000_000_000_000)

    state =
      %{state | pending_calls: Map.put(state.pending_calls, id, {from, method, params})}
      |> ssl_send([@call, id, method, params])

    {:noreply, state}
  end

  defp encode(msg) do
    BertInt.encode!(msg)
  end

  defp decode(msg) do
    BertInt.decode!(msg)
  end

  defp send_hello(state) do
    hello = Diode.self()
    # We don't have server registration atm
    chain_id = 0

    {:noreply, state} = ssl_send(state, [@hello, Object.Wire.encode!(hello), chain_id, []])

    receive do
      {:ssl, _socket, msg} ->
        msg = decode(msg)

        case hd(msg) do
          @hello ->
            {:noreply, state} = handle_msg(msg, state)
            mark_rpc_ready(state)
            {:noreply, state}

          _ ->
            log(state, "expected hello message, but got #{inspect(msg)}")
            {:stop, :normal, state}
        end
    after
      3_000 ->
        log(state, "expected hello message, timeout")
        {:stop, :normal, state}
    end
  end

  def handle_info({:ssl, _sock, omsg}, state) do
    msg = decode(omsg)
    state = %{state | msg_count: state.msg_count + 1}

    # We consider this connection stable after at least 5 minutes and 10 messages
    state =
      if state.stable == false and
           state.msg_count > 10 and
           state.start_time + 300 < System.os_time(:second) do
        GenServer.cast(KademliaLight, {:stable_node, state.node_id})
        %{state | stable: true}
      else
        state
      end

    case handle_msg(msg, state) do
      {reply, state} when not is_atom(reply) ->
        ssl_send(state, reply)

      other ->
        other
    end
  end

  def handle_info({:ssl_closed, info}, state) do
    log(state, "Connection closed by remote. info: #{inspect(info)}")
    {:stop, :normal, state}
  end

  def handle_info(msg, state) do
    case PortCollection.maybe_handle_info(msg, state.ports) do
      ports = %PortCollection{} ->
        {:noreply, %{state | ports: ports}}

      false ->
        log(state, "Unhandled info: #{inspect(msg)}")
        {:noreply, state}
    end
  end

  # Provides a `chain_id` for potential of checking server registration in the corresponding Diode Registry contract
  # `attr` is provided for future attributes, should be a kv-list
  defp handle_msg([@hello, server, _chain_id, _attr], state) do
    log(state, "hello from: #{Wallet.printable(state.node_id)}")
    server = Object.decode!(server)
    id = Wallet.address!(state.node_id)
    ^id = Object.key(server)

    if KademliaLight.register_node(state.node_id, server) == nil do
      raise "Failed to register node #{Wallet.printable(state.node_id)} (stale block_number=#{Object.block_number(server)}, time=#{inspect(Model.KademliaSql.server_time_seconds(server))})"
    end

    if Map.has_key?(state, :peer_port) do
      {:noreply, state}
    else
      port = Server.peer_port(server)
      state = Map.put(state, :peer_port, port)
      {:noreply, %{state | server: server}}
    end
  end

  defp handle_msg([@find_node, id], state) do
    nodes =
      KademliaLight.find_node_lookup(id)
      |> Enum.filter(fn node -> not KademliaRing.is_self(node) end)
      |> map_network_items()

    {[@response, @find_node | nodes], state}
  end

  defp handle_msg([@find_value, id], state) do
    reply =
      case KademliaSql.object(id) do
        nil ->
          nodes =
            KademliaLight.find_node_lookup(id)
            |> Enum.filter(fn node -> not KademliaRing.is_self(node) end)
            |> map_network_items()

          [@response, @find_node | nodes]

        value ->
          [@response, @find_value, value]
      end

    {reply, state}
  end

  defp handle_msg([@store, key, value], state) do
    # Checks are made within KademliaSql
    Debouncer.immediate(
      {__MODULE__, :store, key},
      fn ->
        KademliaSql.maybe_update_object(key, value)
      end,
      10_000
    )

    {[@response, @store, "ok"], state}
  end

  defp handle_msg([@ping], state) do
    {[@response, @ping, @pong], state}
  end

  defp handle_msg([@pong], state) do
    {[@response, @pong, @ping], state}
  end

  defp handle_msg([@response, @find_value, value], state) do
    respond(state, {:value, value})
  end

  defp handle_msg([@reply, id, reply], state) do
    case Map.get(state.pending_calls, id) do
      {from, _method, _params} ->
        GenServer.reply(from, reply)
        {:noreply, %{state | pending_calls: Map.delete(state.pending_calls, id)}}

      nil ->
        {:noreply, state}
    end
  end

  defp handle_msg([@response, :portopen, ref, "ok"], state) do
    case PortCollection.confirm_portopen(state.ports, ref) do
      {:ok, pc} -> {:noreply, %{state | ports: pc}}
      {:error, _reason} -> {:noreply, state}
    end
  end

  defp handle_msg([@response, :portopen, ref, "error", reason], state) do
    {:ok, pc} = PortCollection.deny_portopen(state.ports, ref, reason)
    {:noreply, %{state | ports: pc}}
  end

  defp handle_msg([@response, _cmd | rest], state) do
    respond(state, rest)
  end

  defp handle_msg([@call, id, method, params], state) do
    reply =
      case method do
        "forward_message" -> handle_forward_message(params)
        _ -> %{error: "unknown method"}
      end
      |> Rlp.encode!()

    {[@reply, id, reply], state}
  end

  defp handle_msg([:portopen, portname, ref, device_address], state) do
    pid = PubSub.subscribers({:edge, device_address}) |> List.first()

    case PortCollection.request_portopen(device_address, self(), portname, "rw", pid, ref) do
      {:error, reason} ->
        {[@response, :portopen, ref, "error", reason], state}

      :ok ->
        {[@response, :portopen, ref, "ok"], state}
    end
  end

  defp handle_msg([:portclose, ref], state) do
    case PortCollection.portclose(state.ports, ref) do
      {:ok, pc} -> {:noreply, %{state | ports: pc}}
      {:error, _reason} -> {:noreply, state}
    end
  end

  defp handle_msg([:portsend, ref, data], state) do
    PortCollection.portsend(state.ports, ref, data)
    {:noreply, state}
  end

  defp handle_msg(msg, state) do
    log(state, "Unhandled: #{inspect(msg)}")
    {:noreply, state}
  end

  defp handle_forward_message(params) do
    case Rlpx.list2map(params) do
      %{device_id: device_id, payload: payload, metadata: metadata} ->
        case Network.EdgeV2.send_message(device_id, payload, metadata) do
          :ok -> %{result: :ok}
          :error -> %{error: "device not connected"}
        end

      _ ->
        %{error: "invalid parameters"}
    end
  end

  defp mark_rpc_ready(%{server_pid: server, node_id: node_id}) when node_id != nil do
    address = Wallet.address!(node_id)
    GenServer.cast(server, {:mark_ready, address, self()})
  end

  defp mark_rpc_ready(_state), do: :ok

  defp respond(state, msg) do
    {{:value, {_call, from}}, calls} = :queue.out(state.calls)

    if from != nil do
      :ok = GenServer.reply(from, msg)
    end

    {:noreply, %{state | calls: calls}}
  end

  defp ssl_send(state = %{sender: sender}, data) do
    send(sender, {:send, data})
    {:noreply, %{state | last_send: data}}
  end

  def on_nodeid(nil) do
    :ok
  end

  def on_nodeid(node) do
    OnCrash.call(fn reason ->
      if reason not in [:kill_clone, :normal, :shutdown] do
        log({node, nil}, "down for: #{inspect(reason)}")
        GenServer.cast(KademliaLight, {:failed_node, node})
      end
    end)
  end

  def on_connect_failed(nil, _reason) do
    :ok
  end

  def on_connect_failed(node, reason) do
    log({node, nil}, "down for: #{inspect(reason)}")
    GenServer.cast(KademliaLight, {:failed_node, node})
  end

  defp map_network_items(items) do
    Enum.map(items, &map_network_item/1)
    |> Enum.filter(fn item -> item.object != nil end)
  end

  defp map_network_item(%KademliaLight.Node{node_id: node_id} = item) do
    meta = KademliaLight.node_meta(item.address) || %{}

    %{
      __struct__: KademliaLight.Node,
      last_seen: meta[:last_connected],
      node_id: node_id,
      object: node_object(item),
      retries: meta[:failures] || 0
    }
  end

  defp node_object(%KademliaLight.Node{ring_key: ring_key}) do
    case Model.KademliaSql.object(ring_key) do
      nil -> nil
      binary -> Object.decode!(binary)
    end
  end
end
