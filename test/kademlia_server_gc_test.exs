# Diode Server
# Copyright 2021-2026 Diode
# Licensed under the Diode License, Version 1.1
defmodule KademliaServerGcTest do
  use ExUnit.Case
  import Bitwise

  alias KademliaLight.Node
  alias Model.KademliaSql
  alias DiodeClient.{Object, Wallet}

  @day 86_400

  setup do
    Model.CredSql.set_wallet(Wallet.new())
    KademliaSql.clear()
    KademliaSql.init()
    :ok
  end

  defp signed_server(wallet, block, time_value, host \\ "node.test", version \\ "2.4.17") do
    extra =
      [{"block", block}, {"time", time_value}]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Enum.map(fn {k, v} -> [k, v] end)

    Object.Server.new(host, 41046, 51055, version, extra)
    |> Object.Server.sign(Wallet.privkey!(wallet))
  end

  test "maybe_update_object rejects stale Server even with empty table or force_refresh" do
    wallet = Wallet.new()
    stale_ns = (System.os_time(:second) - 3 * @day) * 1_000_000_000
    stale = signed_server(wallet, 13_419_462, stale_ns, "zombie.test", "1.7.8")
    hkey = KademliaLight.hash(Object.key(stale))

    assert KademliaSql.maybe_update_object(hkey, stale, false) == nil
    assert KademliaSql.maybe_update_object(hkey, stale, true) == nil
    assert KademliaSql.stale_object(hkey) == nil
    assert KademliaSql.object(hkey) == nil
  end

  test "maybe_update_object updates equal-block Server only when signed time is strictly newer" do
    wallet = Wallet.new()
    frozen_block = 16_796_699
    now = System.os_time(:second)
    t_old = (now - 3600) * 1_000_000_000
    t_new = (now - 60) * 1_000_000_000

    old_srv = signed_server(wallet, frozen_block, t_old, "old.test")
    new_srv = signed_server(wallet, frozen_block, t_new, "new.test")
    hkey = KademliaLight.hash(Object.key(old_srv))

    assert KademliaSql.maybe_update_object(hkey, old_srv, false) != nil
    assert Object.Server.host(Object.decode!(KademliaSql.object(hkey))) == "old.test"

    # Strictly newer signed time at same frozen block wins
    assert KademliaSql.maybe_update_object(hkey, new_srv, false) != nil
    assert Object.Server.host(Object.decode!(KademliaSql.object(hkey))) == "new.test"

    # Older signed time at same frozen block must NOT overwrite even with force_refresh
    KademliaSql.maybe_update_object(hkey, old_srv, true)
    assert Object.Server.host(Object.decode!(KademliaSql.object(hkey))) == "new.test"

    # Identical version with force_refresh refreshes stored_at cleanly
    KademliaSql.query!("UPDATE p2p_objects SET stored_at = ?1 WHERE key = ?2", [now - 1000, hkey])
    assert KademliaSql.maybe_update_object(hkey, new_srv, true) != nil

    [[refreshed_at]] =
      KademliaSql.query!("SELECT stored_at FROM p2p_objects WHERE key = ?1", [hkey])

    assert refreshed_at >= now - 5
  end

  test "server_time_ns normalizes ns, us, ms, and s and ignores missing/invalid time" do
    wallet = Wallet.new()
    s = 1_798_443_500

    assert KademliaSql.server_time_ns(signed_server(wallet, 1, s * 1_000_000_000)) ==
             s * 1_000_000_000

    assert KademliaSql.server_time_ns(signed_server(wallet, 1, s * 1_000_000)) ==
             s * 1_000_000_000

    assert KademliaSql.server_time_ns(signed_server(wallet, 1, s * 1_000)) == s * 1_000_000_000
    assert KademliaSql.server_time_ns(signed_server(wallet, 1, s)) == s * 1_000_000_000
    assert KademliaSql.server_time_ns(signed_server(wallet, 1, nil)) == nil
    assert KademliaSql.server_time_ns(signed_server(wallet, 1, 0)) == nil

    # Server without time retains legacy behavior
    no_time = signed_server(wallet, 1, nil, "notime.test")
    hkey = KademliaLight.hash(Object.key(no_time))
    refute KademliaSql.stale_server?(no_time)
    assert KademliaSql.maybe_update_object(hkey, no_time, false) != nil
    assert KademliaSql.object(hkey) != nil

    # Non-Server Data object retains legacy behavior
    data = Object.Data.new(5, "k", "v", Wallet.privkey!(wallet))
    refute KademliaSql.stale_server?(data)
    data_key = KademliaLight.hash(Object.key(data))
    assert KademliaSql.maybe_update_object(data_key, data, false) != nil
    assert KademliaSql.object(data_key) != nil
  end

  test "read paths and refresh_known_good_all silence stale Servers even with fresh stored_at" do
    stale_wallet = Wallet.new()
    fresh_wallet = Wallet.new()
    stale_addr = Wallet.address!(stale_wallet)
    fresh_addr = Wallet.address!(fresh_wallet)
    now = System.os_time(:second)

    stale_srv =
      signed_server(stale_wallet, 13_419_462, (now - 3 * @day) * 1_000_000_000, "stale.test")

    fresh_srv = signed_server(fresh_wallet, 16_796_699, (now - 60) * 1_000_000_000, "fresh.test")
    stale_key = KademliaLight.hash(stale_addr)
    fresh_key = KademliaLight.hash(fresh_addr)

    assert :ok = KademliaSql.sync_registry_nodes([stale_addr, fresh_addr])
    # Simulate pre-existing zombie row with fresh stored_at = now
    KademliaSql.put_object(stale_key, Object.encode!(stale_srv))
    KademliaSql.put_object(fresh_key, Object.encode!(fresh_srv))

    assert KademliaSql.object(stale_key) == nil
    assert KademliaSql.object(fresh_key) != nil

    page_keys = KademliaSql.objects_page(nil, 100) |> Enum.map(&elem(&1, 0))
    refute stale_key in page_keys
    assert fresh_key in page_keys

    range_keys = KademliaSql.objects(0, (1 <<< 256) - 1) |> Enum.map(&elem(&1, 0))
    refute stale_key in range_keys
    assert fresh_key in range_keys

    scan_keys = KademliaSql.scan() |> Enum.map(&elem(&1, 0))
    refute stale_key in scan_keys
    assert fresh_key in scan_keys

    KademliaSql.refresh_known_good_all()
    assert KademliaSql.get_node(stale_addr).known_good == false
    assert KademliaSql.get_node(fresh_addr).known_good == true
  end

  test "prune_stale_objects deletes >4d stale Servers while keeping self, fresh Servers, and on_chain rows" do
    stale_wallet = Wallet.new()
    silenced_wallet = Wallet.new()
    fresh_wallet = Wallet.new()
    stale_addr = Wallet.address!(stale_wallet)
    silenced_addr = Wallet.address!(silenced_wallet)
    fresh_addr = Wallet.address!(fresh_wallet)
    now = System.os_time(:second)

    stale_srv =
      signed_server(stale_wallet, 13_419_462, (now - 5 * @day) * 1_000_000_000, "zombie.test")

    silenced_srv =
      signed_server(silenced_wallet, 16_796_699, (now - 3 * @day) * 1_000_000_000, "mid.test")

    fresh_srv = signed_server(fresh_wallet, 16_796_699, (now - 60) * 1_000_000_000, "live.test")

    self_old_srv =
      signed_server(Diode.wallet(), 16_796_699, (now - 10 * @day) * 1_000_000_000, "self.test")

    stale_key = KademliaLight.hash(stale_addr)
    silenced_key = KademliaLight.hash(silenced_addr)
    fresh_key = KademliaLight.hash(fresh_addr)
    self_key = KademliaRing.key(Diode.wallet())

    assert :ok = KademliaSql.sync_registry_nodes([stale_addr, silenced_addr, fresh_addr])
    # All inserted with stored_at = now
    KademliaSql.put_object(stale_key, Object.encode!(stale_srv))
    KademliaSql.put_object(silenced_key, Object.encode!(silenced_srv))
    KademliaSql.put_object(fresh_key, Object.encode!(fresh_srv))
    KademliaSql.put_object(self_key, Object.encode!(self_old_srv))

    assert KademliaSql.stale_size() == 4
    removed = KademliaSql.prune_stale_objects()
    assert removed == 1

    # >4d zombie deleted from p2p_objects
    assert KademliaSql.stale_object(stale_key) == nil
    # 2d..4d silenced server remains until day 4 (matching existing 2d/4d split)
    assert KademliaSql.stale_object(silenced_key) != nil
    assert KademliaSql.object(silenced_key) == nil
    # fresh server and self preserved
    assert KademliaSql.stale_object(fresh_key) != nil
    assert KademliaSql.stale_object(self_key) != nil
    assert KademliaSql.stale_size() == 3

    # on_chain row stays in p2p_nodes with known_good = false
    stale_meta = KademliaSql.get_node(stale_addr)
    assert stale_meta != nil
    assert stale_meta.known_good == false
    assert KademliaSql.get_node(silenced_addr).known_good == false
    assert KademliaSql.get_node(fresh_addr).known_good == true
  end

  test "find_value_with_rpc ignores stale Server from un-upgraded peers and emits no repair" do
    target = Wallet.new()
    peer = Wallet.new()
    addr = Wallet.address!(target)
    peer_addr = Wallet.address!(peer)
    now = System.os_time(:second)

    assert :ok = KademliaSql.sync_registry_nodes([peer_addr])
    ring = [Node.new(Diode.wallet()), Node.new(peer)]
    :ets.insert(:kademlia_network, {:ring, ring})
    online = %{peer_addr => self()}

    stale_encoded =
      signed_server(target, 13_419_462, (now - 30 * @day) * 1_000_000_000, "zombie.test")
      |> Object.encode!()

    parent = self()

    rpc_fun = fn nodes, call ->
      case call do
        [:find_value, _] ->
          Enum.map(nodes, fn _ -> {:value, stale_encoded} end)

        [:store, _k, _v] ->
          send(parent, :unexpected_repair)
          Enum.map(nodes, fn _ -> ["ok"] end)
      end
    end

    assert KademliaLight.find_value_with_rpc(addr, rpc_fun, online) == nil
    refute_received :unexpected_repair
    assert KademliaSql.stale_object(KademliaLight.hash(addr)) == nil
  end

  test "find_value_via_bootstrap_peers ignores stale Server and picks newer-time on equal block" do
    target = Wallet.new()
    b1 = Wallet.new()
    b2 = Wallet.new()
    now = System.os_time(:second)
    ring = [Node.new(Diode.wallet())]
    :ets.insert(:kademlia_network, {:ring, ring})

    stale_encoded =
      signed_server(target, 13_419_462, (now - 10 * @day) * 1_000_000_000, "stale.test")
      |> Object.encode!()

    older_encoded =
      signed_server(target, 16_796_699, (now - 3600) * 1_000_000_000, "older.test")
      |> Object.encode!()

    newer_encoded =
      signed_server(target, 16_796_699, (now - 30) * 1_000_000_000, "newer.test")
      |> Object.encode!()

    {:ok, p_stale} = ServerGcStubPeer.start_link(stale_encoded)
    {:ok, p_older} = ServerGcStubPeer.start_link(older_encoded)
    {:ok, p_newer} = ServerGcStubPeer.start_link(newer_encoded)

    assert KademliaLight.find_value_via_bootstrap_peers(
             Wallet.address!(target),
             %{Wallet.address!(b1) => p_stale},
             ring
           ) == nil

    result =
      KademliaLight.find_value_via_bootstrap_peers(
        Wallet.address!(target),
        %{Wallet.address!(b1) => p_older, Wallet.address!(b2) => p_newer},
        ring
      )

    assert result == newer_encoded
  end

  test "anti-entropy does not push already-stored stale Server objects" do
    self_w = Diode.wallet()
    peer = Wallet.new()
    stale = Wallet.new()
    now = System.os_time(:second)

    assert :ok = KademliaSql.sync_registry_nodes([Wallet.address!(peer)])
    ring = [Node.new(self_w), Node.new(peer)]
    :ets.insert(:kademlia_network, {:ring, ring})

    stale_srv = signed_server(stale, 13_419_462, (now - 5 * @day) * 1_000_000_000, "zombie.test")
    KademliaSql.put_object(KademliaLight.hash(Object.key(stale_srv)), Object.encode!(stale_srv))

    rpc_fun = fn _nodes, _call ->
      flunk("anti-entropy must not push stale Server objects")
    end

    online = %{Wallet.address!(peer) => self()}

    {attempted, _cursor} =
      KademliaLight.anti_entropy_with_rpc_test(rpc_fun, online, batch: 100, ring: ring)

    assert attempted == []
  end

  test "F1: objects_page and anti-entropy advance past silenced Server rows within batch" do
    self_w = Diode.wallet()
    peer = Wallet.new()
    stale_w = Wallet.new()
    now = System.os_time(:second)

    assert :ok = KademliaSql.sync_registry_nodes([Wallet.address!(peer)])
    ring = [Node.new(self_w), Node.new(peer)]
    :ets.insert(:kademlia_network, {:ring, ring})

    # Insert 105 fresh rows (keys 1..105) plus 2 silenced 3d-old Server rows inside first 100
    stale_srv1 =
      signed_server(stale_w, 13_419_462, (now - 3 * @day) * 1_000_000_000, "stale1.test")

    stale_srv2 =
      signed_server(Wallet.new(), 13_419_462, (now - 3 * @day) * 1_000_000_000, "stale2.test")

    KademliaSql.put_object(<<10::256>>, Object.encode!(stale_srv1))
    KademliaSql.put_object(<<50::256>>, Object.encode!(stale_srv2))

    for i <- 1..105, i not in [10, 50] do
      val =
        Object.Data.new(i, "ae", "v#{i}", Wallet.privkey!(Wallet.new()))
        |> Object.encode!()

      KademliaSql.put_object(<<i::256>>, val)
    end

    page1 = KademliaSql.objects_page(nil, 100)
    assert length(page1) == 100
    assert {<<102::256>>, _} = List.last(page1)
    refute Enum.any?(page1, fn {k, _} -> k in [<<10::256>>, <<50::256>>] end)

    page2 = KademliaSql.objects_page(<<102::256>>, 100)
    assert Enum.map(page2, &elem(&1, 0)) == [<<103::256>>, <<104::256>>, <<105::256>>]

    # Verify anti-entropy cursor advances past page 1 rather than resetting to nil
    rpc_fun = fn nodes, _call -> Enum.map(nodes, fn _ -> ["ok"] end) end
    online = %{Wallet.address!(peer) => self()}

    {_attempted1, cursor1} =
      KademliaLight.anti_entropy_with_rpc_test(rpc_fun, online, batch: 100, ring: ring)

    assert cursor1 == <<102::256>>

    {_attempted2, cursor2} =
      KademliaLight.anti_entropy_with_rpc_test(rpc_fun, online,
        cursor: cursor1,
        batch: 100,
        ring: ring
      )

    assert cursor2 == nil
  end

  test "F2: malformed extra, 6-tuple classic server, and corrupt binaries never crash" do
    wallet = Wallet.new()

    classic =
      {:server, "classic.test", 1, 2, "1.0.0", "sig"}
      |> Object.Server.sign(Wallet.privkey!(wallet))

    nil_extra =
      {:server, "nilextra.test", 1, 2, "1.0.0", nil, "sig"}
      |> Object.Server.sign(Wallet.privkey!(wallet))

    assert KademliaSql.server_time_ns(classic) == nil
    assert KademliaSql.server_time_ns(nil_extra) == nil
    refute KademliaSql.stale_server?(classic)
    refute KademliaSql.stale_server?(nil_extra)

    # Corrupt binary in DB is silenced consistently across read paths and never crashes
    bad_key = <<250::256>>
    KademliaSql.put_object(bad_key, <<1, 2, 3, 4, 5>>)
    refute KademliaSql.stale_server?(<<1, 2, 3, 4, 5>>)
    assert KademliaSql.object(bad_key) == nil
    assert KademliaSql.objects_page(nil, 100) == []
    assert is_list(KademliaSql.scan())
    assert is_integer(KademliaSql.prune_stale_objects())

    # Corrupt binary and non-binary from peers are ignored cleanly and repaired in do_find_value_quorum
    b1 = Wallet.new()
    b2 = Wallet.new()
    good = signed_server(wallet, 16_796_699, System.os_time(:second) * 1_000_000_000, "good.test")
    good_enc = Object.encode!(good)
    {:ok, p_bad} = ServerGcStubPeer.start_link(<<9, 9, 9>>)
    {:ok, p_good} = ServerGcStubPeer.start_link(good_enc)
    ring = [Node.new(Diode.wallet())]
    :ets.insert(:kademlia_network, {:ring, ring})

    assert KademliaLight.find_value_via_bootstrap_peers(
             Wallet.address!(wallet),
             %{Wallet.address!(b1) => p_bad, Wallet.address!(b2) => p_good},
             ring
           ) == good_enc

    # R1 regression: do_find_value_quorum needs_repair must not crash on corrupt/non-binary {:value, val}
    p_corrupt = Node.new(Wallet.new())
    p_nonbin = Node.new(Wallet.new())
    p_valid = Node.new(Wallet.new())

    assert :ok =
             KademliaSql.sync_registry_nodes([
               p_corrupt.address,
               p_nonbin.address,
               p_valid.address
             ])

    :ets.insert(:kademlia_network, {:ring, [p_corrupt, p_nonbin, p_valid]})
    online = %{p_corrupt.address => self(), p_nonbin.address => self(), p_valid.address => self()}
    parent = self()

    rpc_fun = fn nodes, call ->
      case call do
        [:find_value, _] ->
          Enum.map(nodes, fn
            %{address: a} when a == p_corrupt.address -> {:value, <<9, 9, 9>>}
            %{address: a} when a == p_nonbin.address -> {:value, :not_a_binary}
            %{address: a} when a == p_valid.address -> {:value, good_enc}
          end)

        [:store, _k, ^good_enc] ->
          send(parent, {:repaired, Enum.map(nodes, & &1.address)})
          Enum.map(nodes, fn _ -> ["ok"] end)
      end
    end

    assert KademliaLight.find_value_with_rpc(Wallet.address!(wallet), rpc_fun, online) == good_enc
    assert_receive {:repaired, repaired}
    assert p_corrupt.address in repaired
    assert p_nonbin.address in repaired
    refute p_valid.address in repaired
  end

  test "F5: future-skewed signed time is rejected and cannot pin dead endpoints" do
    wallet = Wallet.new()
    now = System.os_time(:second)
    future_srv = signed_server(wallet, 16_796_699, (now + 365 * @day) * 1_000_000_000, "fut.test")
    now_srv = signed_server(wallet, 16_796_699, (now - 10) * 1_000_000_000, "now.test")
    hkey = KademliaLight.hash(Object.key(future_srv))

    assert KademliaSql.stale_server?(future_srv)
    assert KademliaSql.maybe_update_object(hkey, future_srv, false) == nil
    assert KademliaSql.newer_object?(future_srv, now_srv) == true
    assert KademliaSql.newer_object?(now_srv, future_srv) == false

    # Exact upper skew boundary (+3600s allowed, +3601s rejected)
    at_limit = signed_server(wallet, 16_796_699, (now + 3600) * 1_000_000_000, "limit.test")
    over_limit = signed_server(wallet, 16_796_699, (now + 3601) * 1_000_000_000, "over.test")
    refute KademliaSql.stale_server?(at_limit, now - 2 * @day, now + 3600)
    assert KademliaSql.stale_server?(over_limit, now - 2 * @day, now + 3600)

    # Pre-existing future row is silenced, pruned by prune_stale_objects, and replaced by valid now_srv
    KademliaSql.put_object(hkey, Object.encode!(future_srv))
    assert KademliaSql.object(hkey) == nil
    assert KademliaSql.prune_stale_objects() == 1
    assert KademliaSql.stale_object(hkey) == nil

    KademliaSql.put_object(hkey, Object.encode!(future_srv))
    assert KademliaSql.maybe_update_object(hkey, now_srv, false) != nil
    assert Object.Server.host(Object.decode!(KademliaSql.object(hkey))) == "now.test"
  end

  test "F6: fresh lower-block Server replaces stale higher-block Server and triggers repair" do
    target = Wallet.new()
    p_stale = Node.new(Wallet.new())
    p_fresh = Node.new(Wallet.new())
    now = System.os_time(:second)

    stale_high =
      signed_server(target, 200, (now - 3 * @day) * 1_000_000_000, "stale-high.test")

    fresh_low = signed_server(target, 100, (now - 30) * 1_000_000_000, "fresh-low.test")
    hkey = KademliaLight.hash(Wallet.address!(target))

    # Store stale high-block server with fresh stored_at
    KademliaSql.put_object(hkey, Object.encode!(stale_high))
    assert KademliaSql.object(hkey) == nil

    # Fresh lower-block server must replace it
    assert KademliaSql.maybe_update_object(hkey, fresh_low, false) != nil
    assert Object.Server.host(Object.decode!(KademliaSql.object(hkey))) == "fresh-low.test"

    # Peer returning stale high-block server must be repaired with fresh lower-block server
    assert :ok = KademliaSql.sync_registry_nodes([p_stale.address, p_fresh.address])
    ring = [p_stale, p_fresh]
    :ets.insert(:kademlia_network, {:ring, ring})
    online = %{p_stale.address => self(), p_fresh.address => self()}
    stale_enc = Object.encode!(stale_high)
    fresh_enc = Object.encode!(fresh_low)
    parent = self()

    rpc_fun = fn nodes, call ->
      case call do
        [:find_value, _] ->
          Enum.map(nodes, fn
            %{address: a} when a == p_stale.address -> {:value, stale_enc}
            %{address: a} when a == p_fresh.address -> {:value, fresh_enc}
          end)

        [:store, _k, ^fresh_enc] ->
          send(parent, {:repaired, Enum.map(nodes, & &1.address)})
          Enum.map(nodes, fn _ -> ["ok"] end)
      end
    end

    assert KademliaLight.find_value_with_rpc(Wallet.address!(target), rpc_fun, online) ==
             fresh_enc

    assert_receive {:repaired, repaired}
    assert p_stale.address in repaired
    refute p_fresh.address in repaired
  end

  test "F7: self known_good stays true even if self server object is aged" do
    now = System.os_time(:second)

    self_old =
      signed_server(Diode.wallet(), 16_796_699, (now - 10 * @day) * 1_000_000_000, "self.test")

    assert :ok = KademliaSql.sync_registry_nodes([])
    KademliaSql.put_object(KademliaRing.key(Diode.wallet()), Object.encode!(self_old))
    KademliaSql.prune_stale_objects()
    KademliaSql.refresh_known_good_all()
    assert KademliaSql.get_node(Diode.address()).known_good == true
  end

  test "F4: prune_stale_servers uses chunked scan (>100 rows) and preserves fresh/self rows" do
    now = System.os_time(:second)

    fresh_keys =
      for i <- 1..5 do
        w = Wallet.new()
        s = signed_server(w, 16_796_699, (now - 30) * 1_000_000_000, "f#{i}.test")
        k = KademliaLight.hash(Object.key(s))
        KademliaSql.put_object(k, Object.encode!(s))
        k
      end

    self_old =
      signed_server(Diode.wallet(), 16_796_699, (now - 10 * @day) * 1_000_000_000, "self.test")

    self_key = KademliaRing.key(Diode.wallet())
    KademliaSql.put_object(self_key, Object.encode!(self_old))

    for i <- 1..110 do
      w = Wallet.new()
      s = signed_server(w, 13_419_462, (now - 5 * @day) * 1_000_000_000, "z#{i}.test")
      KademliaSql.put_object(KademliaLight.hash(Object.key(s)), Object.encode!(s))
    end

    assert KademliaSql.prune_stale_objects() == 110
    assert KademliaSql.stale_size() == 6
    assert KademliaSql.stale_object(self_key) != nil
    Enum.each(fresh_keys, fn k -> assert KademliaSql.object(k) != nil end)
  end
end

defmodule ServerGcStubPeer do
  use GenServer

  def start_link(value), do: GenServer.start_link(__MODULE__, value)

  @impl true
  def init(value), do: {:ok, value}

  @impl true
  def handle_call({:rpc, _call}, _from, value) do
    {:reply, {:value, value}, value}
  end
end
