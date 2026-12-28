# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Model.KademliaSql do
  alias RemoteChain.RPCCache
  alias Model.Sql
  alias DiodeClient.{Object, Wallet}
  alias KademliaLight.Node
  import DiodeClient.Object.TicketV2, only: :macros
  import Wallet
  require Logger

  @day_seconds 86_400
  # Don't report after two days
  @stale_silence_seconds @day_seconds * 2
  def stale_silence_deadline(), do: now_seconds() - @stale_silence_seconds
  # Prune after four days
  @stale_prune_seconds @day_seconds * 4
  def stale_prune_deadline(), do: now_seconds() - @stale_prune_seconds
  # Reject Server timestamps further ahead than 1 hour of local clock
  @max_future_skew_seconds 3_600
  def max_future_server_time_seconds(), do: now_seconds() + @max_future_skew_seconds

  def query!(sql, params \\ []) do
    Sql.query!(__MODULE__, sql, params)
  end

  def init() do
    query!("""
        CREATE TABLE IF NOT EXISTS p2p_objects (
          key BLOB PRIMARY KEY,
          object BLOB,
          stored_at INTEGER NOT NULL
        )
    """)

    ensure_stored_at_column()

    query!("""
        CREATE TABLE IF NOT EXISTS p2p_nodes (
          address BLOB PRIMARY KEY,
          ring_key BLOB NOT NULL,
          on_chain INTEGER NOT NULL DEFAULT 0,
          known_good INTEGER NOT NULL DEFAULT 0,
          failures INTEGER NOT NULL DEFAULT 0,
          last_connected INTEGER,
          last_error INTEGER,
          next_retry INTEGER,
          first_failure INTEGER,
          synced_at INTEGER NOT NULL DEFAULT 0
        )
    """)

    query!("CREATE INDEX IF NOT EXISTS idx_p2p_nodes_ring_key ON p2p_nodes(ring_key)")
    query!("CREATE INDEX IF NOT EXISTS idx_p2p_nodes_on_chain ON p2p_nodes(on_chain)")
  end

  defp ensure_stored_at_column() do
    unless has_column?("stored_at") do
      query!("ALTER TABLE p2p_objects ADD COLUMN stored_at INTEGER NOT NULL DEFAULT 0")
      query!("UPDATE p2p_objects SET stored_at = strftime('%s','now') WHERE stored_at = 0")
    end
  end

  defp has_column?(column) do
    query!("PRAGMA table_info(p2p_objects)")
    |> Enum.any?(fn [_, name, _type, _notnull, _default, _pk] -> name == column end)
  end

  def clear() do
    query!("DELETE FROM p2p_objects")
    query!("DELETE FROM p2p_nodes")
  end

  def clear_nodes() do
    query!("DELETE FROM p2p_nodes")
  end

  def sync_registry_nodes(addresses \\ nil) do
    {addresses, preserve_on_empty?} =
      case addresses do
        nil ->
          case Contract.NodeRegistry.nodes_above(Shell.ether(1)) do
            {:error, reason} ->
              Logger.error("Node registry sync failed: #{inspect(reason)}")
              {:error, true}

            [] ->
              Logger.warning(
                "Node registry returned no nodes above 1 DIODE; preserving existing p2p_nodes"
              )

              {[], true}

            list when is_list(list) ->
              {list, false}
          end

        list when is_list(list) ->
          {list, false}
      end

    sync_registry_nodes_result(addresses, preserve_on_empty?)
  end

  @doc false
  def sync_registry_nodes_result(addresses, preserve_on_empty?) do
    cond do
      addresses == :error ->
        :error

      addresses == [] and preserve_on_empty? ->
        ensure_self_node_for_init()
        GenServer.cast(KademliaLight, :reload_ring)
        :ok

      true ->
        apply_registry_nodes(addresses)
    end
  end

  defp apply_registry_nodes(addresses) do
    now = now_seconds()
    registry_set = MapSet.new(addresses)

    removed =
      query!("SELECT address FROM p2p_nodes WHERE on_chain = 1")
      |> Enum.map(&hd/1)
      |> Enum.filter(fn addr -> not MapSet.member?(registry_set, addr) end)

    query!("BEGIN IMMEDIATE")

    try do
      for addr <- removed do
        query!("DELETE FROM p2p_nodes WHERE address = ?1", [addr])
      end

      for address <- addresses do
        ring_key = KademliaRing.key(address)

        query!(
          """
          INSERT INTO p2p_nodes (address, ring_key, on_chain, synced_at)
          VALUES (?1, ?2, 1, ?3)
          ON CONFLICT(address) DO UPDATE SET
            on_chain = 1,
            ring_key = excluded.ring_key,
            synced_at = excluded.synced_at
          """,
          [address, ring_key, now]
        )
      end

      ensure_self_node(now)
      query!("COMMIT")
    rescue
      exception ->
        _ = query!("ROLLBACK")
        reraise(exception, __STACKTRACE__)
    end

    refresh_known_good_all()
    GenServer.cast(KademliaLight, :reload_ring)

    if removed != [] do
      KademliaLight.kick_anti_entropy()
    end

    :ok
  end

  def ensure_self_node_for_init() do
    ensure_self_node(now_seconds())
  end

  defp ensure_self_node(now) do
    address = Diode.address()
    ring_key = KademliaRing.key(Diode.wallet())

    query!(
      """
      INSERT INTO p2p_nodes (address, ring_key, on_chain, known_good, synced_at, last_connected)
      VALUES (?1, ?2, 1, 1, ?3, ?3)
      ON CONFLICT(address) DO UPDATE SET
        on_chain = 1,
        ring_key = excluded.ring_key,
        known_good = 1
      """,
      [address, ring_key, now]
    )
  end

  @doc false
  def safe_decode(encoded) when is_binary(encoded) do
    {:ok, Object.decode!(encoded)}
  rescue
    _ -> :error
  end

  def safe_decode(_other), do: :error

  defp servable_encoded?(encoded, cutoff, max_future) do
    case safe_decode(encoded) do
      {:ok, obj} -> not stale_server?(obj, cutoff, max_future)
      :error -> false
    end
  end

  @doc false
  def server_time_ns(object)
      when is_tuple(object) and elem(object, 0) == :server and tuple_size(object) >= 7 do
    case Object.Server.extra(object) do
      extra when is_list(extra) ->
        val =
          Enum.find_value(extra, fn
            ["time", v] when is_integer(v) and v > 0 -> v
            _ -> nil
          end)

        cond do
          is_nil(val) -> nil
          val >= 100_000_000_000_000_000 -> val
          val >= 100_000_000_000_000 -> val * 1_000
          val >= 100_000_000_000 -> val * 1_000_000
          true -> val * 1_000_000_000
        end

      _ ->
        nil
    end
  end

  def server_time_ns(_object), do: nil

  @doc false
  def server_time_seconds(object) do
    case server_time_ns(object) do
      nil -> nil
      ns -> div(ns, 1_000_000_000)
    end
  end

  @doc false
  def stale_server?(
        object_or_encoded,
        cutoff \\ stale_silence_deadline(),
        max_future \\ max_future_server_time_seconds()
      )

  def stale_server?(encoded, cutoff, max_future) when is_binary(encoded) do
    case safe_decode(encoded) do
      {:ok, obj} -> stale_server?(obj, cutoff, max_future)
      :error -> false
    end
  end

  def stale_server?(object, cutoff, max_future)
      when is_tuple(object) and elem(object, 0) == :server do
    case server_time_seconds(object) do
      t when is_integer(t) -> t < cutoff or t > max_future
      _ -> false
    end
  end

  def stale_server?(_object, _cutoff, _max_future), do: false

  @doc false
  def newer_object?(existing_object, new_object) do
    existing_block = Object.block_number(existing_object)
    new_block = Object.block_number(new_object)

    cond do
      existing_block < new_block ->
        true

      existing_block == new_block and elem(existing_object, 0) == :server and
          elem(new_object, 0) == :server ->
        max_future = max_future_server_time_seconds()
        existing_ns = valid_server_time_ns(existing_object, max_future)
        new_ns = valid_server_time_ns(new_object, max_future)
        is_integer(new_ns) and (is_nil(existing_ns) or existing_ns < new_ns)

      true ->
        false
    end
  end

  defp valid_server_time_ns(object, max_future_s) do
    case server_time_ns(object) do
      ns when is_integer(ns) ->
        if div(ns, 1_000_000_000) > max_future_s, do: nil, else: ns

      _ ->
        nil
    end
  end

  @doc false
  def same_object_version?(existing_object, new_object) do
    if Object.block_number(existing_object) == Object.block_number(new_object) do
      if elem(existing_object, 0) == :server and elem(new_object, 0) == :server do
        server_time_ns(existing_object) == server_time_ns(new_object)
      else
        true
      end
    else
      false
    end
  end

  def refresh_known_good_all() do
    self_addr = Diode.address()
    cutoff = stale_silence_deadline()
    max_future = max_future_server_time_seconds()

    query!(
      """
      SELECT n.address, n.known_good, o.object
      FROM p2p_nodes n
      LEFT JOIN p2p_objects o ON o.key = n.ring_key AND o.stored_at > ?1
      WHERE n.on_chain = 1
      """,
      [cutoff]
    )
    |> Enum.each(fn [address, current_kg, object_blob] ->
      new_kg =
        cond do
          address == self_addr ->
            1

          is_nil(object_blob) ->
            0

          true ->
            encoded = BertInt.decode!(object_blob)
            if servable_encoded?(encoded, cutoff, max_future), do: 1, else: 0
        end

      if new_kg != current_kg do
        query!("UPDATE p2p_nodes SET known_good = ?1 WHERE address = ?2", [new_kg, address])
      end
    end)
  end

  def refresh_known_good(address) do
    ring_key = KademliaRing.key(address)
    kg = if object(ring_key) != nil, do: 1, else: 0

    query!("UPDATE p2p_nodes SET known_good = ?1 WHERE address = ?2", [kg, address])
    kg == 1
  end

  def list_on_chain_nodes() do
    query!(
      "SELECT address, ring_key, known_good, failures, last_connected, last_error, next_retry, first_failure FROM p2p_nodes WHERE on_chain = 1"
    )
    |> Enum.map(&row_to_node/1)
  end

  def get_node(address) do
    case query!(
           "SELECT address, ring_key, known_good, failures, last_connected, last_error, next_retry, first_failure FROM p2p_nodes WHERE address = ?1",
           [address]
         ) do
      [row] -> row_to_meta(row)
      [] -> nil
    end
  end

  defp row_to_node([
         address,
         ring_key,
         known_good,
         failures,
         last_connected,
         last_error,
         next_retry,
         first_failure
       ]) do
    node = Node.new(Wallet.from_address(address))

    {node,
     %{
       known_good: known_good == 1,
       failures: failures || 0,
       last_connected: last_connected,
       last_error: last_error,
       next_retry: next_retry,
       first_failure: first_failure,
       ring_key: ring_key
     }}
  end

  defp row_to_meta(row) do
    {_node, meta} = row_to_node(row)
    meta
  end

  def upsert_node_from_connection(wallet() = node_id, attrs \\ %{}) do
    address = Wallet.address!(node_id)
    ring_key = KademliaRing.key(node_id)
    now = now_seconds()

    known_good = if Map.get(attrs, :known_good, false), do: 1, else: 0
    last_connected = Map.get(attrs, :last_connected, now)
    on_chain = if Map.get(attrs, :on_chain, false), do: 1, else: 0

    query!(
      """
      INSERT INTO p2p_nodes (address, ring_key, on_chain, known_good, last_connected, synced_at, failures, first_failure, last_error, next_retry)
      VALUES (?1, ?2, ?3, ?4, ?5, ?5, 0, NULL, NULL, NULL)
      ON CONFLICT(address) DO UPDATE SET
        known_good = MAX(p2p_nodes.known_good, excluded.known_good),
        last_connected = COALESCE(excluded.last_connected, p2p_nodes.last_connected),
        failures = 0,
        first_failure = NULL,
        last_error = NULL,
        next_retry = NULL
      """,
      [address, ring_key, on_chain, known_good, last_connected]
    )
  end

  def mark_stable(wallet() = node_id) do
    address = Wallet.address!(node_id)
    refresh_known_good(address)

    query!(
      """
      UPDATE p2p_nodes SET
        known_good = 1,
        failures = 0,
        first_failure = NULL,
        last_error = NULL,
        next_retry = NULL,
        last_connected = ?1
      WHERE address = ?2
      """,
      [now_seconds(), address]
    )
  end

  def mark_failed(wallet() = node_id, next_retry) do
    address = Wallet.address!(node_id)
    now = now_seconds()

    if get_node(address) == nil do
      upsert_node_from_connection(node_id, %{})
    end

    meta = get_node(address) || %{known_good: false, failures: 0, first_failure: nil}

    first_failure =
      if meta.known_good and (meta.first_failure == nil or meta.failures == 0) do
        now
      else
        meta.first_failure || now
      end

    failures = meta.failures + 1

    query!(
      """
      UPDATE p2p_nodes SET
        failures = ?1,
        last_error = ?2,
        next_retry = ?3,
        first_failure = ?4
      WHERE address = ?5
      """,
      [failures, now, next_retry, first_failure, address]
    )
  end

  def delete_nodes_by_ring_keys(keys) when is_list(keys) do
    for key <- keys do
      query!("DELETE FROM p2p_nodes WHERE ring_key = ?1 AND address != ?2", [
        key,
        Diode.address()
      ])
    end
  end

  def archive() do
    query!("UPDATE p2p_objects SET stored_at = ?1", [stale_silence_deadline()])
  end

  def stale_size() do
    case query!("SELECT COUNT(*) FROM p2p_objects") do
      [[count]] -> count
      [] -> 0
    end
  end

  def size() do
    case query!("SELECT COUNT(*) FROM p2p_objects WHERE stored_at > ?1", [
           stale_silence_deadline()
         ]) do
      [[count]] -> count
      [] -> 0
    end
  end

  def append!(_key, _value) do
    throw(:not_implemented)
  end

  def maybe_update_object(key, object) do
    maybe_update_object(key, object, false)
  end

  def maybe_update_object(key, encoded_object, force_refresh) when is_binary(encoded_object) do
    object = Object.decode!(encoded_object)
    maybe_update_object(key, object, force_refresh)
  end

  def maybe_update_object(key, object, force_refresh) when is_tuple(object) do
    hkey = KademliaLight.hash(Object.key(object))
    # Checking that we got a valid object
    if key == nil or key == hkey do
      if stale_server?(object) do
        nil
      else
        # querying stale objects to ensure we won't re-store a stale object
        case stale_object_ext(hkey) do
          nil ->
            put_object(hkey, Object.Wire.encode!(object))

          {existing, stale?} ->
            existing_object = Object.decode!(existing)

            case {Object.modname(existing_object), Object.modname(object)} do
              {Object.TicketV1, Object.TicketV2} ->
                put_object(hkey, Object.Wire.encode!(object))

              {Object.TicketV2, Object.TicketV1} ->
                existing_object

              _ ->
                if stale_server?(existing_object) or newer_object?(existing_object, object) do
                  put_object(hkey, Object.Wire.encode!(object))
                else
                  if force_refresh and same_object_version?(existing_object, object) do
                    put_object(hkey, Object.Wire.encode!(object))
                  else
                    if stale? do
                      nil
                    else
                      existing_object
                    end
                  end
                end
            end
        end
      end
    end
  end

  def put_object(key, object) do
    query!(
      "REPLACE INTO p2p_objects (key, object, stored_at) VALUES(?1, ?2, ?3)",
      [key, BertInt.encode!(object), now_seconds()]
    )

    object
  end

  def delete_object(key) do
    query!("DELETE FROM p2p_objects WHERE key = ?1", [key])
  end

  def object(key) do
    cutoff = stale_silence_deadline()
    max_future = max_future_server_time_seconds()

    case Sql.query!(
           __MODULE__,
           "SELECT object FROM p2p_objects WHERE key = ?1 AND stored_at > ?2",
           [key, cutoff]
         ) do
      [[object_blob]] ->
        encoded = BertInt.decode!(object_blob)
        if servable_encoded?(encoded, cutoff, max_future), do: encoded, else: nil

      [] ->
        nil
    end
  end

  def stale_object(key) do
    case Sql.query!(__MODULE__, "SELECT object FROM p2p_objects WHERE key = ?1", [key]) do
      [[object_blob]] -> BertInt.decode!(object_blob)
      [] -> nil
    end
  end

  defp stale_object_ext(key) do
    case Sql.query!(__MODULE__, "SELECT object, stored_at FROM p2p_objects WHERE key = ?1", [key]) do
      [[object_blob, stored_at]] ->
        {BertInt.decode!(object_blob), stored_at < stale_silence_deadline()}

      [] ->
        nil
    end
  end

  def scan() do
    cutoff = stale_silence_deadline()
    max_future = max_future_server_time_seconds()

    query!("SELECT key, object FROM p2p_objects WHERE stored_at > ?1", [cutoff])
    |> Enum.reduce([], fn [key, object_blob], acc ->
      encoded = BertInt.decode!(object_blob)

      case safe_decode(encoded) do
        {:ok, obj} ->
          if stale_server?(obj, cutoff, max_future), do: acc, else: [{key, obj} | acc]

        :error ->
          acc
      end
    end)
    |> Enum.reverse()
  end

  def objects(range_start, range_end) do
    bstart = <<range_start::integer-size(256)>>
    bend = <<range_end::integer-size(256)>>

    rows =
      if range_start < range_end do
        query!(
          "SELECT key, object FROM p2p_objects WHERE (key >= ?1 AND key <= ?2) AND stored_at > ?3",
          [bstart, bend, stale_silence_deadline()]
        )
      else
        query!(
          "SELECT key, object FROM p2p_objects WHERE (key >= ?1 OR key <= ?2) AND stored_at > ?3",
          [bstart, bend, stale_silence_deadline()]
        )
      end

    decode_object_rows(rows)
  end

  def objects_page(after_key \\ nil, limit \\ 100)
      when is_integer(limit) and limit > 0 do
    cutoff = stale_silence_deadline()
    max_future = max_future_server_time_seconds()
    collect_objects_page(after_key, limit, cutoff, max_future, [])
  end

  defp collect_objects_page(_after_key, remaining, _cutoff, _max_future, acc)
       when remaining <= 0 do
    Enum.reverse(acc)
  end

  defp collect_objects_page(after_key, remaining, cutoff, max_future, acc) do
    rows =
      query!(
        """
        SELECT key, object FROM p2p_objects
        WHERE stored_at > ?1 AND (?2 IS NULL OR key > ?2)
        ORDER BY key ASC
        LIMIT ?3
        """,
        [cutoff, after_key, remaining]
      )

    if rows == [] do
      Enum.reverse(acc)
    else
      {new_acc, kept_count} =
        Enum.reduce(rows, {acc, 0}, fn [key, object_blob], {inner_acc, count} ->
          encoded = BertInt.decode!(object_blob)

          if servable_encoded?(encoded, cutoff, max_future) do
            {[{key, encoded} | inner_acc], count + 1}
          else
            {inner_acc, count}
          end
        end)

      if length(rows) < remaining do
        Enum.reverse(new_acc)
      else
        [last_key, _] = List.last(rows)
        collect_objects_page(last_key, remaining - kept_count, cutoff, max_future, new_acc)
      end
    end
  end

  defp decode_object_rows(rows) do
    cutoff = stale_silence_deadline()
    max_future = max_future_server_time_seconds()

    Enum.reduce(rows, [], fn [key, object_blob], acc ->
      encoded = BertInt.decode!(object_blob)
      if servable_encoded?(encoded, cutoff, max_future), do: [{key, encoded} | acc], else: acc
    end)
    |> Enum.reverse()
  end

  defp await(chain) do
    case RPCCache.whereis(chain) do
      nil ->
        Logger.warning("Waiting for RPC cache to start for #{chain}")
        Process.sleep(5000)
        await(chain)

      _ ->
        :ok
    end
  end

  def prune_stale_objects() do
    cutoff = stale_prune_deadline()
    removed = prune_stale_chunk(cutoff, 0)

    if removed > 0 do
      Logger.info("Removed #{removed} stale ticket objects")
    end

    server_removed = prune_stale_servers(cutoff)

    if server_removed > 0 do
      refresh_known_good_all()
      Logger.info("Removed #{server_removed} stale server objects")
    end

    removed + server_removed
  end

  defp prune_stale_servers(cutoff) do
    self = KademliaRing.key(Diode.wallet())
    max_future = max_future_server_time_seconds()
    prune_stale_servers_chunk(self, nil, cutoff, max_future, 0)
  end

  defp prune_stale_servers_chunk(self, after_key, cutoff, max_future, acc) do
    rows =
      query!(
        """
        SELECT key, object FROM p2p_objects
        WHERE key != ?1 AND (?2 IS NULL OR key > ?2)
        ORDER BY key ASC
        LIMIT 100
        """,
        [self, after_key]
      )

    case rows do
      [] ->
        acc

      _ ->
        stale_rows =
          Enum.filter(rows, fn [_key, object_blob] ->
            encoded = BertInt.decode!(object_blob)
            stale_server?(encoded, cutoff, max_future)
          end)

        deleted =
          Enum.reduce(stale_rows, 0, fn [key, object_blob], count ->
            # Guard against concurrent same-second refresh by matching the exact blob
            rows_deleted =
              query!(
                "DELETE FROM p2p_objects WHERE key = ?1 AND object = ?2 RETURNING 1",
                [key, object_blob]
              )

            count + length(rows_deleted)
          end)

        [last_key, _] = List.last(rows)
        new_acc = acc + deleted

        if length(rows) < 100 do
          new_acc
        else
          prune_stale_servers_chunk(self, last_key, cutoff, max_future, new_acc)
        end
    end
  end

  defp prune_stale_chunk(cutoff, acc) do
    self = KademliaRing.key(Diode.wallet())

    stale_keys =
      query!("SELECT key FROM p2p_objects WHERE stored_at < ?1 AND key != ?2 LIMIT 100", [
        cutoff,
        self
      ])
      |> Enum.map(&hd/1)

    case stale_keys do
      [] ->
        acc

      keys ->
        KademliaLight.drop_nodes(keys)

        for key <- keys do
          query!("DELETE FROM p2p_objects WHERE key = ?1", [key])
        end

        prune_stale_chunk(cutoff, acc + length(keys))
    end
  end

  defp now_seconds(), do: System.os_time(:second)

  def clear_invalid_objects() do
    await(Chains.Diode)
    await(Chains.Base)
    epoch = TicketStore.epoch() - 1

    count =
      scan()
      |> Enum.filter(fn {_key, obj} ->
        case obj do
          ticketv2(epoch: tepoch) -> tepoch >= epoch
          _ -> false
        end
      end)
      |> Enum.map(fn {key, obj} ->
        # After a chain fork some signatures might have become invalid
        hash = obj |> Object.key() |> KademliaLight.hash()

        if key != hash do
          Logger.warning(
            "Clearing invalid object #{Base.encode16(key)} != #{Base.encode16(hash)}"
          )

          query!("DELETE FROM p2p_objects WHERE key = ?1", [key])
        end
      end)
      |> Enum.count()

    Logger.info("Consolidated #{count} objects")
  end
end
