# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule KademliaLight do
  @moduledoc """
  K* light-node DHT: geometric ring over on-chain NodeRegistry members,
  node metadata in SQLite, live connection state in ETS.

  Replication uses Dynamo-style quorum: N=3 replicas, W=2 writes, R=2 reads.
  Local node counts toward W and R. Correctness depends on reaching W/R peers
  among the same on-chain replica set, not on a fully connected mesh.
  """
  use GenServer
  alias KademliaLight.Node
  alias Network.PeerHandlerV2
  alias DiodeClient.{Base16, ETSLru, Object, Object.Server, Wallet}
  alias Model.KademliaSql
  require Logger

  @n 3
  @w 2
  @r 1
  @ets_table :kademlia_network
  @anti_entropy_interval :timer.minutes(5)
  @anti_entropy_batch 100
  @join_catchup_debounce :timer.minutes(2)
  @contact_interval :timer.minutes(1)
  @discover_batch 40
  @discover_throttle_seconds 3600
  @discover_throttle_table :kademlia_discover_throttle
  @max_retry_seconds 6 * 3600
  @fib_max_index 28
  @rpc_lookup_timeout 2000
  @rpc_read_timeout 800
  # Upper bound for GenServer.call to PeerHandler; avoids hung spawns if peer deadlocks.
  @rpc_peer_call_timeout 30_000

  defstruct ring: [], version: 3

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__, hibernate_after: 5_000)
  end

  def store(object) when is_tuple(object) do
    key = Object.key(object)
    value = Object.Wire.encode!(object)
    store(key, value)
  end

  def store(key, value) when is_binary(value) do
    hkey = hash(key)
    KademliaSql.maybe_update_object(hkey, value)
    quorum_store_remote(hkey, value, &rpc/2)
  end

  def find_value(key) do
    key = hash(key)

    result = get_cached(&do_find_value_quorum/1, {:find_value, key}, key)

    case result do
      {:value, value} ->
        value = merge_local_find_value(key, value)
        value

      :miss ->
        case KademliaSql.object(key) do
          nil ->
            nil

          local_ret ->
            repair_replicas(key, local_ret)
            local_ret
        end

      _ ->
        nil
    end
  end

  def find_node_object(address) do
    if address == Diode.address() do
      Diode.self()
    end ||
      case find_nodes(address) do
        [] ->
          nil

        [first | _] ->
          case Wallet.address!(first.node_id) do
            ^address -> node_object(first)
            _ -> nil
          end
      end ||
      with binary when is_binary(binary) <- find_value(address) do
        Object.decode!(binary)
      end
  end

  def find_nodes(key, online \\ nil) do
    nearest_online_n(hash(key), online)
  end

  def find_node_objects(key, online \\ nil, limit \\ @n) do
    key = hash(key)
    ready = online || ready_connections()

    ring_nodes()
    |> online_ring(ready)
    |> KademliaRing.nearest(key)
    |> take_node_objects(limit)
  end

  def find_node_lookup(key) do
    key = hash(key)
    get_cached(&replica_hint_nodes/1, {:find_node_lookup, key}, key)
  end

  def network() do
    GenServer.call(__MODULE__, :network, 30_000)
  end

  def ring_nodes() do
    case :ets.lookup(@ets_table, :ring) do
      [{:ring, nodes}] -> nodes
      _ -> [Node.new(Diode.wallet())]
    end
  end

  def node_meta(address) do
    case :ets.lookup(@ets_table, address) do
      [{^address, meta}] -> meta
      _ -> KademliaSql.get_node(address)
    end
  end

  def register_node(node_id, server) do
    if Model.KademliaSql.maybe_update_object(nil, server, true) do
      address = Wallet.address!(node_id)
      KademliaSql.refresh_known_good(address)
      KademliaSql.upsert_node_from_connection(node_id, %{known_good: false})
      GenServer.cast(__MODULE__, {:register_node, node_id})
      :ok
    end
  end

  def drop_nodes(keys) when is_list(keys) do
    GenServer.call(__MODULE__, {:drop_nodes, keys}, 60_000)
  end

  def kick_anti_entropy do
    Debouncer.immediate2(
      :anti_entropy,
      fn -> run_anti_entropy() end,
      @anti_entropy_interval
    )
  end

  def reset() do
    GenServer.call(__MODULE__, :reset)
  end

  def append(key, value, store_self \\ false) do
    GenServer.call(__MODULE__, {:append, key, value, store_self})
  end

  @impl true
  def init(:ok) do
    :ets.new(@ets_table, [:named_table, :set, :public, read_concurrency: true])

    :ets.new(@discover_throttle_table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true
    ])

    ETSLru.new(__MODULE__, 2048, fn value ->
      case value do
        nil -> false
        [] -> false
        _ -> true
      end
    end)

    old_path = Diode.data_dir("kademlia_light.etf")

    if File.exists?(old_path) do
      Logger.info("Ignoring legacy kademlia_light.etf (network is registry-backed now)")
      File.rm(old_path)
    end

    ring = load_ring()
    write_ets_ring(ring)

    {:ok, %__MODULE__{ring: ring, version: 3}, {:continue, :bootstrap}}
  end

  @impl true
  def handle_continue(:bootstrap, state) do
    case KademliaSql.sync_registry_nodes() do
      :error -> KademliaSql.ensure_self_node_for_init()
      :ok -> :ok
    end

    ring = load_ring()
    write_ets_ring(ring)
    state = %{state | ring: ring}

    :timer.send_interval(@contact_interval, :contact_nodes)
    :timer.send_interval(@anti_entropy_interval, :anti_entropy)

    {:noreply, _} = handle_info(:contact_nodes, state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:reset, _from, _state) do
    :ets.delete_all_objects(@ets_table)
    :ets.delete_all_objects(@discover_throttle_table)
    KademliaSql.clear_nodes()
    ring = [Node.new(Diode.wallet())]
    write_ets_ring(ring)
    {:reply, :ok, %__MODULE__{ring: ring}}
  end

  def handle_call({:drop_nodes, keys}, _from, state) do
    KademliaSql.delete_nodes_by_ring_keys(keys)
    ring = load_ring()
    write_ets_ring(ring)
    {:reply, :ok, %{state | ring: ring}}
  end

  def handle_call(:network, _from, state) do
    {:reply, state.ring, state}
  end

  def handle_call({:append, key, value, _store_self}, _from, state) do
    KademliaSql.append!(key, value)
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast(:reload_ring, state) do
    ring = load_ring()
    write_ets_ring(ring)
    {:noreply, %{state | ring: ring}}
  end

  def handle_cast({:register_node, node_id}, state) do
    KademliaSql.upsert_node_from_connection(node_id, %{known_good: false})
    ring = load_ring()
    write_ets_ring(ring)
    ensure_node_connection(Node.new(node_id))
    {:noreply, %{state | ring: ring}}
  end

  def handle_cast({:stable_node, node_id}, state) do
    KademliaSql.mark_stable(node_id)
    update_ets_meta(node_id)
    queue_join_catchup(Node.new(node_id))
    {:noreply, state}
  end

  def handle_cast({:failed_node, node_id}, state) do
    next_retry = next_retry_at(KademliaSql.get_node(Wallet.address!(node_id)) || %{failures: 1})
    KademliaSql.mark_failed(node_id, next_retry)
    update_ets_meta(node_id)
    {:noreply, state}
  end

  @impl true
  def handle_info(:contact_nodes, state) do
    ring = state.ring

    spawn(fn ->
      found = discover_registry_objects(ring)
      missing = registry_nodes_missing_object(ring)

      if found > 0 or missing > 0 do
        Logger.info(
          "Registry discovery: found #{found} objects, #{missing} on-chain nodes still without endpoint"
        )
      end

      contact_registry_nodes(ring)
    end)

    contact_seed_nodes()
    {:noreply, state}
  end

  def handle_info(:anti_entropy, state) do
    kick_anti_entropy()
    {:noreply, state}
  end

  def rpc(nodes, call) when is_list(nodes) do
    me = self()
    ref = make_ref()

    Enum.map(nodes, fn node ->
      spawn_link(fn ->
        send(me, {ref, rpc(node, call)})
      end)
    end)
    |> Enum.map(fn _pid ->
      receive do
        {^ref, ret} -> ret
      end
    end)
  end

  def rpc(%Node{node_id: node_id}, call) do
    address = Wallet.address!(node_id)

    case Map.get(ready_connections(), address) do
      nil ->
        []

      pid ->
        rpc_with_cutoff(node_id, pid, call)
    end
  end

  defp ready_connections do
    Network.PeerServer.get_ready_connections()
  end

  defp rpc_with_cutoff(node_id, pid, call, timeout \\ @rpc_lookup_timeout) do
    parent = self()
    ref = make_ref()
    log_ref = make_ref()

    spawn(fn ->
      logger = spawn(fn -> log_rpc_after_cutoff(node_id, log_ref, timeout) end)

      t0 = System.monotonic_time(:millisecond)
      result = rpc_call_result(pid, call)
      ms = System.monotonic_time(:millisecond) - t0
      send(parent, {ref, :done, ms, result})
      send(logger, {log_ref, ms, result})
    end)

    receive do
      {^ref, :done, _ms, result} ->
        normalize_rpc_result(node_id, result)
    after
      timeout ->
        []
    end
  end

  defp rpc_read(nodes, call) when is_list(nodes) do
    me = self()
    ref = make_ref()

    Enum.map(nodes, fn node ->
      spawn_link(fn ->
        send(me, {ref, rpc_read_node(node, call)})
      end)
    end)
    |> Enum.map(fn _pid ->
      receive do
        {^ref, ret} -> ret
      end
    end)
  end

  defp rpc_read_node(%Node{node_id: node_id}, call) do
    address = Wallet.address!(node_id)

    case Map.get(ready_connections(), address) do
      nil ->
        []

      pid ->
        rpc_with_cutoff(node_id, pid, call, @rpc_read_timeout)
    end
  end

  defp rpc_call_result(pid, call) do
    try do
      GenServer.call(pid, {:rpc, call}, @rpc_peer_call_timeout)
    rescue
      error -> {:rpc_error, error}
    catch
      :exit, reason -> {:rpc_exit, reason}
    end
  end

  defp normalize_rpc_result(node_id, result) do
    case result do
      {:rpc_error, error} ->
        Logger.warning(
          "Failed to get a result from #{Wallet.printable(node_id)} #{inspect(error)}"
        )

        []

      {:rpc_exit, {:normal, _}} ->
        []

      {:rpc_exit, reason} ->
        Logger.warning(
          "Failed to get a result from #{Wallet.printable(node_id)} #{inspect(reason)}"
        )

        []

      other ->
        other
    end
  end

  @doc false
  def rpc_with_cutoff_test(node_id, pid, call), do: rpc_with_cutoff(node_id, pid, call)

  defp log_rpc_after_cutoff(node_id, log_ref, timeout) do
    printable = Wallet.printable(node_id)

    receive do
      {^log_ref, ms, _result} when ms > timeout ->
        Logger.info(
          "Slow RPC from #{printable} completed in #{ms}ms (lookup cutoff #{timeout}ms)"
        )

      {^log_ref, _ms, _result} ->
        :ok
    after
      120_000 ->
        Logger.info("RPC from #{printable} did not complete (lookup cutoff #{timeout}ms)")
    end
  end

  def rpcast(%Node{} = node, call) do
    GenServer.cast(ensure_node_connection(node), {:rpc, call})
  end

  defp queue_join_catchup(node) do
    Debouncer.apply(
      {:join_catchup, node.address},
      fn ->
        join_catchup_with_rpc(node, &rpc/2, ready_connections(), ring_nodes())
      end,
      @join_catchup_debounce
    )
  end

  defp join_catchup_with_rpc(%Node{} = node, rpc_fun, ready, ring)
       when is_function(rpc_fun, 2) and is_map(ready) and is_list(ring) do
    if not Map.has_key?(ready, node.address) do
      []
    else
      for {key, value} <- KademliaSql.objects_page(nil, @anti_entropy_batch),
          in_nearest_n?(ring, key, node.address) do
        rpc_fun.([node], [PeerHandlerV2.store(), key, value])
        key
      end
    end
  end

  defp run_anti_entropy do
    cursor =
      case :ets.lookup(@ets_table, :anti_entropy_cursor) do
        [{:anti_entropy_cursor, cursor}] -> cursor
        _ -> nil
      end

    ready = ready_connections()

    {attempted, next_cursor} =
      do_anti_entropy(cursor, @anti_entropy_batch, &rpc/2, ready, ring_nodes())

    :ets.insert(@ets_table, {:anti_entropy_cursor, next_cursor})

    if attempted != [] do
      Logger.info(
        "Anti-entropy: attempted #{length(attempted)} object(s) (batch=#{@anti_entropy_batch})"
      )
    end

    :ok
  end

  defp do_anti_entropy(cursor, batch, rpc_fun, ready, ring)
       when is_integer(batch) and is_function(rpc_fun, 2) and is_list(ring) do
    page = KademliaSql.objects_page(cursor, batch)

    attempted =
      for {key, value} <- page, in_nearest_n?(ring, key, :self) do
        repair_replicas_with_rpc(key, value, rpc_fun, ready)
        key
      end

    {attempted, next_page_cursor(page, batch)}
  end

  defp next_page_cursor([], _batch), do: nil

  defp next_page_cursor(page, batch) do
    if length(page) < batch do
      nil
    else
      {key, _} = List.last(page)
      key
    end
  end

  defp in_nearest_n?(ring, key, :self) do
    ring
    |> KademliaRing.nearest_n(key, @n)
    |> Enum.any?(&KademliaRing.is_self/1)
  end

  defp in_nearest_n?(ring, key, address) when is_binary(address) do
    ring
    |> KademliaRing.nearest_n(key, @n)
    |> Enum.any?(fn %Node{address: addr} -> addr == address end)
  end

  defp load_ring() do
    nodes =
      KademliaSql.list_on_chain_nodes()
      |> Enum.map(fn {node, _meta} -> node end)

    self_node = Node.new(Diode.wallet())

    if Enum.any?(nodes, fn n -> KademliaRing.is_self(n) end) do
      nodes
    else
      [self_node | nodes]
    end
  end

  defp write_ets_ring(ring) do
    :ets.insert(@ets_table, {:ring, ring})
    ready = ready_connections()

    for node <- ring do
      update_ets_meta(node.node_id, ready)
    end
  end

  defp update_ets_meta(node_id, ready \\ nil) do
    address = Wallet.address!(node_id)
    meta = KademliaSql.get_node(address) || %{}
    ready = ready || ready_connections()

    meta =
      Map.merge(meta, %{
        connected: Map.has_key?(ready, address) or KademliaRing.is_self(node_id)
      })

    :ets.insert(@ets_table, {address, meta})
  end

  @doc false
  def discover_registry_objects(ring \\ nil) do
    ring = ring || ring_nodes()

    ready = ready_connections()

    if map_size(ready) == 0 do
      0
    else
      now = System.os_time(:second)

      found =
        ring
        |> registry_nodes_missing_object_list()
        |> Enum.shuffle()
        |> Enum.take(@discover_batch)
        |> Enum.reduce(0, fn node, acc ->
          if discover_throttled?(node.address, now) do
            acc
          else
            :ets.insert(@discover_throttle_table, {node.address, now})

            case discover_one_node(node) do
              :found -> acc + 1
              _ -> acc
            end
          end
        end)

      KademliaSql.refresh_known_good_all()
      found
    end
  end

  @doc false
  def registry_nodes_missing_object(ring \\ nil) do
    (ring || ring_nodes())
    |> registry_nodes_missing_object_list()
    |> length()
  end

  defp registry_nodes_missing_object_list(ring) do
    ring
    |> Enum.reject(&KademliaRing.is_self/1)
    |> Enum.filter(fn %Node{ring_key: ring_key} ->
      KademliaSql.object(ring_key) == nil
    end)
  end

  defp discover_throttled?(address, now) do
    case :ets.lookup(@discover_throttle_table, address) do
      [{^address, last}] when now - last < @discover_throttle_seconds -> true
      _ -> false
    end
  end

  defp discover_one_node(%Node{address: address, ring_key: ring_key}) do
    if KademliaSql.object(ring_key) != nil do
      :already
    else
      case discover_find_value(address) do
        nil ->
          :miss

        value when is_binary(value) ->
          KademliaSql.maybe_update_object(ring_key, value)
          KademliaSql.refresh_known_good(address)
          :found
      end
    end
  end

  defp discover_find_value(address) do
    find_value(address) || find_value_via_bootstrap_peers(address)
  end

  @doc false
  def bootstrap_peer_nodes(ready \\ nil, ring \\ nil) do
    ready = ready || ready_connections()
    ring_address_set = ring_address_set(ring || ring_nodes())

    ready
    |> Map.keys()
    |> Enum.reject(fn addr ->
      addr == Diode.address() or MapSet.member?(ring_address_set, addr)
    end)
    |> Enum.map(&bootstrap_peer_node/1)
  end

  @doc false
  def find_value_via_bootstrap_peers(address, ready \\ nil, ring \\ nil) do
    key = hash(address)
    ready = ready || ready_connections()
    nodes = bootstrap_peer_nodes(ready, ring)

    if nodes == [] do
      nil
    else
      nodes
      |> rpc_read_ready([PeerHandlerV2.find_value(), key], ready)
      |> Enum.reduce([], &append_value_response/2)
      |> quorum_select_value()
    end
  end

  defp rpc_read_ready(nodes, call, ready) when is_list(nodes) do
    me = self()
    ref = make_ref()

    Enum.map(nodes, fn node ->
      spawn_link(fn ->
        send(me, {ref, rpc_read_ready_node(node, call, ready)})
      end)
    end)
    |> Enum.map(fn _pid ->
      receive do
        {^ref, ret} -> ret
      end
    end)
  end

  defp rpc_read_ready_node(%Node{node_id: node_id, address: address}, call, ready) do
    case Map.get(ready, address) do
      nil -> []
      pid -> rpc_with_cutoff(node_id, pid, call, @rpc_read_timeout)
    end
  end

  defp bootstrap_peer_node(address) do
    %Node{
      address: address,
      node_id: Wallet.from_address(address),
      ring_key: KademliaRing.key(address)
    }
  end

  defp ring_address_set(ring) do
    ring |> Enum.map(& &1.address) |> MapSet.new()
  end

  defp contact_registry_nodes(ring) do
    ready = ready_connections()
    now = System.os_time(:second)

    for node <- ring, not KademliaRing.is_self(node) do
      address = node.address
      meta = KademliaSql.get_node(address)

      if meta != nil and KademliaSql.object(node.ring_key) != nil do
        if Map.has_key?(ready, address) do
          KademliaSql.upsert_node_from_connection(node.node_id, %{
            known_good: true,
            last_connected: now
          })

          update_ets_meta(node.node_id, ready)
        else
          if should_retry?(meta, now) do
            ensure_node_connection(node)
          end
        end
      end
    end
  end

  defp contact_seed_nodes() do
    list = Diode.default_peer_list()
    Logger.info("Contacting #{length(list)} seeds")

    for peer_server <- list do
      %URI{userinfo: node_id, host: address, port: port} = URI.parse(peer_server)

      id =
        case node_id do
          nil -> Wallet.new()
          str -> Wallet.from_address(Base16.decode(str))
        end

      Network.PeerServer.ensure_node_connection(id, address, port)
    end
  end

  defp should_retry?(meta, now) do
    case meta.next_retry do
      nil -> true
      t when t <= now -> true
      _ -> false
    end
  end

  def next_retry_at(nil), do: System.os_time(:second)

  def next_retry_at(meta) do
    failures = Map.get(meta, :failures, 0) || 0
    last = Map.get(meta, :last_error) || System.os_time(:second)
    last + fib_delay(failures)
  end

  defp fib_delay(0), do: 0

  defp fib_delay(failures) do
    n = min(failures, @fib_max_index)
    min(fib(n), @max_retry_seconds)
  end

  defp fib(n) when n <= 0, do: 0
  defp fib(1), do: 1
  defp fib(2), do: 1

  defp fib(n) do
    {_a, b} = Enum.reduce(2..n, {1, 1}, fn _, {a, b} -> {b, a + b} end)
    b
  end

  defp ensure_node_connection(%Node{node_id: node_id} = node) do
    if KademliaRing.is_self(node) do
      Network.PeerServer.ensure_node_connection(
        node_id,
        "localhost",
        Diode.peer2_port()
      )
    else
      case KademliaSql.object(node.ring_key) do
        nil ->
          :error

        encoded ->
          server = Object.decode!(encoded)
          host = Server.host(server)
          port = Server.peer_port(server)
          Network.PeerServer.ensure_node_connection(node_id, host, port)
      end
    end
  end

  defp do_find_value_quorum(key, rpc_fun \\ &rpc_read/2, online \\ nil, repair_fun \\ &rpc/2) do
    local_value = KademliaSql.object(key)
    value_responses = if local_value, do: [local_value], else: []

    {replica_remote, _} = replica_targets(key, online)

    results =
      if replica_remote == [] do
        []
      else
        rpc_fun.(replica_remote, [PeerHandlerV2.find_value(), key])
      end

    value_responses =
      Enum.zip(replica_remote, results)
      |> Enum.reduce(value_responses, fn {_node, result}, responses ->
        absorb_peer_hints(peer_hint_list(result))
        append_value_response(result, responses)
      end)

    if read_quorum_met?(length(value_responses)) do
      case quorum_select_value(value_responses) do
        nil ->
          :miss

        best ->
          needs_repair =
            Enum.filter(Enum.zip(replica_remote, results), fn {_node, res} ->
              case res do
                {:value, val} ->
                  case KademliaSql.safe_decode(val) do
                    {:ok, obj} ->
                      KademliaSql.stale_server?(obj) or
                        (choose_newer_value(val, best) == best and val != best)

                    :error ->
                      true
                  end

                _ ->
                  true
              end
            end)
            |> Enum.map(&elem(&1, 0))

          if needs_repair != [] do
            spawn(fn -> repair_fun.(needs_repair, [PeerHandlerV2.store(), key, best]) end)
          end

          {:value, best}
      end
    else
      :miss
    end
  end

  defp append_value_response({:value, value}, responses) do
    case KademliaSql.safe_decode(value) do
      {:ok, obj} ->
        if KademliaSql.stale_server?(obj), do: responses, else: [value | responses]

      :error ->
        responses
    end
  end

  defp append_value_response(_result, responses), do: responses

  defp choose_newer_value(value, nil), do: value

  defp choose_newer_value(value, best) do
    best_obj = Object.decode!(best)
    value_obj = Object.decode!(value)

    if KademliaSql.newer_object?(value_obj, best_obj) do
      best
    else
      value
    end
  end

  defp peer_hint_list({:value, _}), do: []
  defp peer_hint_list(list) when is_list(list), do: list
  defp peer_hint_list(_), do: []

  @doc false
  def replica_targets(hkey, online \\ nil) do
    ready = online || ready_connections()

    nearest =
      ring_nodes()
      |> filter_online(ready)
      |> KademliaRing.nearest_n(hkey, @n)

    self_in_set? = Enum.any?(nearest, &KademliaRing.is_self/1)

    remote =
      nearest
      |> Enum.reject(&KademliaRing.is_self/1)

    {remote, self_in_set?}
  end

  defp replica_candidates(hkey, online) do
    ready = online || ready_connections()

    ring_nodes()
    |> KademliaRing.nearest(hkey)
    |> Enum.reject(&KademliaRing.is_self/1)
    |> filter_online(ready)
  end

  defp sort_connected_first(nodes, online) do
    Enum.sort_by(nodes, fn %Node{address: address} ->
      if Map.has_key?(online, address), do: 0, else: 1
    end)
  end

  @doc false
  def sort_connected_first_test(nodes, online), do: sort_connected_first(nodes, online)

  defp quorum_store_remote(hkey, value, rpc_fun, online \\ nil) do
    all_candidates = replica_candidates(hkey, online)

    {initial, _} = replica_targets(hkey, online)
    initial = if initial == [], do: Enum.take(all_candidates, @n), else: initial

    case do_quorum_store(hkey, value, rpc_fun, initial, all_candidates, MapSet.new(), online) do
      :ok ->
        :ok

      {:error, :quorum_not_met, stats} ->
        Logger.warning("store quorum not met for #{Base16.encode(hkey)}: #{inspect(stats)}")

        {:error, :quorum_not_met, stats}
    end
  end

  defp do_quorum_store(hkey, value, rpc_fun, batch, all_candidates, tried, online) do
    ready = online || ready_connections()

    ready_batch =
      Enum.filter(batch, fn %Node{address: address} ->
        Map.has_key?(ready, address)
      end)

    results =
      if ready_batch == [] do
        []
      else
        rpc_fun.(ready_batch, [PeerHandlerV2.store(), hkey, value])
      end

    %{acked: acked} = classify_store_results(ready_batch, results)

    tried =
      Enum.reduce(ready_batch, tried, fn node, acc ->
        MapSet.put(acc, KademliaRing.key(node))
      end)

    total = 1 + length(acked)

    if total >= @w do
      :ok
    else
      remaining =
        Enum.reject(all_candidates, fn node ->
          MapSet.member?(tried, KademliaRing.key(node))
        end)

      fallback = Enum.take(remaining, @n)

      if fallback == [] do
        {:error, :quorum_not_met, %{acked: total, tried: MapSet.size(tried)}}
      else
        do_quorum_store(hkey, value, rpc_fun, fallback, all_candidates, tried, online)
      end
    end
  end

  @doc false
  def store_ack?(result), do: result == ["ok"] or result == "ok"

  defp classify_store_results(nodes, results) do
    Enum.zip(nodes, results)
    |> Enum.reduce(%{acked: [], failed: []}, fn {node, result}, acc ->
      if store_ack?(result) do
        %{acc | acked: [node | acc.acked]}
      else
        %{acc | failed: [node | acc.failed]}
      end
    end)
  end

  @doc false
  def write_quorum_met?(remote_acks) when is_integer(remote_acks) do
    1 + remote_acks >= @w
  end

  @doc false
  def read_quorum_met?(response_count) when is_integer(response_count) do
    response_count >= @r
  end

  @doc false
  def quorum_select_value([]), do: nil

  def quorum_select_value([value]), do: value

  def quorum_select_value(values) do
    Enum.reduce(values, fn value, acc -> choose_newer_value(value, acc) end)
  end

  defp merge_local_find_value(key, remote_value) do
    if KademliaSql.stale_server?(remote_value) do
      KademliaSql.object(key)
    else
      case KademliaSql.object(key) do
        nil ->
          remote_value

        local_ret ->
          if KademliaSql.newer_object?(Object.decode!(local_ret), Object.decode!(remote_value)) do
            KademliaSql.put_object(key, remote_value)
            remote_value
          else
            local_ret
          end
      end
    end
  end

  defp repair_replicas(key, value) when is_binary(value) do
    repair_replicas_with_rpc(key, value, &rpc/2, nil)
  end

  defp repair_replicas_with_rpc(key, value, rpc_fun, online)
       when is_binary(value) and is_function(rpc_fun, 2) do
    {remote, _} = replica_targets(key, online)

    if remote != [] do
      results = rpc_fun.(remote, [PeerHandlerV2.store(), key, value])
      repaired = classify_store_results(remote, results).acked

      if repaired != [] do
        Logger.debug(
          "repair_replicas #{Base16.encode(key)}: pushed to #{length(repaired)} peer(s)"
        )
      end
    end

    :ok
  end

  @doc false
  def store_with_rpc(key, value, rpc_fun, online \\ nil) when is_function(rpc_fun, 2) do
    hkey = hash(key)
    KademliaSql.maybe_update_object(hkey, value)
    quorum_store_remote(hkey, value, rpc_fun, online)
  end

  @doc false
  def find_value_with_rpc(key, rpc_fun, online \\ nil) when is_function(rpc_fun, 2) do
    key = hash(key)

    case do_find_value_quorum(key, rpc_fun, online, rpc_fun) do
      {:value, value} ->
        value = merge_local_find_value(key, value)
        value

      :miss ->
        case KademliaSql.object(key) do
          nil -> nil
          local_ret -> local_ret
        end
    end
  end

  @doc false
  def repair_replicas_with_rpc_test(key, value, rpc_fun, ready)
      when is_function(rpc_fun, 2) and is_map(ready) do
    repair_replicas_with_rpc(hash(key), value, rpc_fun, ready)
  end

  @doc false
  def anti_entropy_with_rpc_test(rpc_fun, ready, opts \\ [])
      when is_function(rpc_fun, 2) and is_map(ready) do
    cursor = Keyword.get(opts, :cursor)
    batch = Keyword.get(opts, :batch, @anti_entropy_batch)
    ring = Keyword.get(opts, :ring) || ring_nodes()
    do_anti_entropy(cursor, batch, rpc_fun, ready, ring)
  end

  @doc false
  def join_catchup_with_rpc_test(node, rpc_fun, ready, opts \\ [])
      when is_function(rpc_fun, 2) and is_map(ready) do
    ring = Keyword.get(opts, :ring) || ring_nodes()
    join_catchup_with_rpc(node, rpc_fun, ready, ring)
  end

  @doc false
  def absorb_peer_hints(items) when is_list(items) do
    Enum.each(items, fn
      %{object: object} when not is_nil(object) ->
        KademliaSql.maybe_update_object(nil, object)

      _ ->
        :ok
    end)
  end

  def nearest_n(key, online \\ nil) do
    ready = online || ready_connections()

    ring_nodes()
    |> filter_online(ready)
    |> KademliaRing.nearest_n(key, @n)
  end

  def nearest_online_n(key, online \\ nil, n \\ @n) do
    ready = online || ready_connections()

    ring_nodes()
    |> online_ring(ready)
    |> KademliaRing.nearest_n(key, n)
  end

  defp online_ring(nodes, ready) do
    nodes
    |> filter_online(ready)
    |> Enum.reject(&KademliaRing.is_self/1)
  end

  defp take_node_objects(nodes, limit) do
    Enum.reduce_while(nodes, [], fn node, acc ->
      if length(acc) >= limit do
        {:halt, acc}
      else
        case node_object(node) do
          nil -> {:cont, acc}
          object -> {:cont, acc ++ [object]}
        end
      end
    end)
  end

  defp replica_hint_nodes(key) do
    ring_nodes()
    |> KademliaRing.nearest_n(key, @n)
    |> Enum.reject(&KademliaRing.is_self/1)
  end

  def filter_online(list, online \\ ready_connections()) do
    Enum.filter(list, fn %Node{node_id: wallet} = node ->
      KademliaRing.is_self(node) or Map.has_key?(online, Wallet.address!(wallet))
    end)
  end

  defp node_object(%Node{} = node) do
    case KademliaSql.object(node.ring_key) do
      nil -> nil
      binary -> Object.decode!(binary)
    end
  end

  @cache_timeout 20_000

  @doc false
  def get_cached_test(fun, cache_key, arg), do: get_cached(fun, cache_key, arg)

  defp get_cached(fun, cache_key, arg) do
    ets_key = {fun, cache_key}

    case ETSLru.get(__MODULE__, ets_key) do
      nil ->
        ETSLru.fetch(__MODULE__, ets_key, fn -> fun.(arg) end)

      other ->
        Debouncer.immediate(
          ets_key,
          fn -> ETSLru.put(__MODULE__, ets_key, fun.(arg)) end,
          @cache_timeout
        )

        other
    end
  end

  def hash(binary) do
    Diode.hash(binary)
  end
end
