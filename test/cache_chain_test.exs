# Diode Server
# Copyright 2021-2026 Diode
# Licensed under the Diode License, Version 1.1
defmodule CacheChainTest do
  use ExUnit.Case, async: false

  setup do
    dir = Path.join(System.tmp_dir!(), "cache_chain_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    db_path = Path.join(dir, "lru.sq3")
    mem_name = :"cache_chain_mem_#{System.unique_integer([:positive])}"

    {:ok, mem_pid} = start_supervised({BinaryLRU, [name: mem_name, max_memory_size: 100_000]})
    _ = mem_pid

    if Process.whereis(Exqlite.LRU) == nil do
      start_supervised!({Exqlite.LRU, file_path: db_path})
    else
      Exqlite.LRU.flush(Exqlite.LRU)
    end

    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, cc: CacheChain.new(BinaryLRU.handle(mem_name), %Exqlite.LRU{}), mem: mem_name}
  end

  test "put/3 invalidates stale promoted entry in backing tier so eviction cannot resurrect orphan",
       %{cc: cc, mem: mem} do
    key = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cf9f", false]}
    orphan = %{"result" => %{"hash" => "0x000002bf33"}}
    canonical = %{"result" => %{"hash" => "0x0000081232"}}

    # First write goes to memory; second read promotes orphan to Exqlite.LRU.
    CacheChain.put(cc, key, orphan)
    assert CacheChain.get(cc, key) == orphan
    assert Exqlite.LRU.get(Exqlite.LRU, key) == orphan

    # Reorg refresh overwrites memory tier and must not leave stale orphan in SQLite.
    CacheChain.put(cc, key, canonical)
    assert CacheChain.get(cc, key) == canonical

    # Simulate memory eviction or node restart.
    BinaryLRU.flush(mem)
    refute CacheChain.get(cc, key) == orphan
  end

  test "put/3 on a cold key does not write through or delete from backing tier", %{
    cc: cc,
    mem: mem
  } do
    key = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa1", false]}
    value = %{"result" => %{"hash" => "0x0000003105"}}

    CacheChain.put(cc, key, value)
    assert Exqlite.LRU.get(Exqlite.LRU, key) == nil

    # Memory tier still serves it; only second read promotes to SQLite.
    assert CacheChain.get(cc, key) == value
    assert Exqlite.LRU.get(Exqlite.LRU, key) == value

    BinaryLRU.flush(mem)
    assert CacheChain.get(cc, key) == value
  end

  test "put/3 invalidates stale entry in backing tier even when primary tier is cold",
       %{cc: cc, mem: mem} do
    key = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa2", false]}
    orphan = %{"result" => %{"hash" => "0x000002bf33"}}
    canonical = %{"result" => %{"hash" => "0x0000081232"}}

    # Seed stale value only in backing tier (e.g. after BinaryLRU flush/restart).
    Exqlite.LRU.set(Exqlite.LRU, key, orphan)
    BinaryLRU.flush(mem)
    assert BinaryLRU.get(BinaryLRU.handle(mem), key) == nil

    CacheChain.put(cc, key, canonical)
    assert Exqlite.LRU.get(Exqlite.LRU, key) == nil

    BinaryLRU.flush(mem)
    assert CacheChain.get(cc, key) == nil
  end

  test "peek/2 reads both tiers without promoting into primary or backing tier",
       %{cc: cc, mem: mem} do
    key_a = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa3", false]}
    val_a = %{"result" => %{"hash" => "0x0000aaaa"}}
    key_b = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa4", false]}
    val_b = %{"result" => %{"hash" => "0x0000bbbb"}}

    # Entry only in primary tier must not be promoted to SQLite by peek/2.
    CacheChain.put(cc, key_a, val_a)
    assert CacheChain.peek(cc, key_a) == val_a
    assert Exqlite.LRU.get(Exqlite.LRU, key_a) == nil

    # Entry only in backing tier must not be promoted to memory by peek/2.
    Exqlite.LRU.set(Exqlite.LRU, key_b, val_b)
    assert CacheChain.peek(cc, key_b) == val_b
    assert BinaryLRU.get(BinaryLRU.handle(mem), key_b) == nil
  end

  test "concurrent get/2 and delete/2 serialize per key via LocalLock so delete cannot resurrect stale value",
       %{cc: cc, mem: mem} do
    key = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa5", false]}
    orphan = %{"result" => %{"hash" => "0x000002bf33"}}

    # Seed orphan in both tiers, then race get/2 promotion against delete/2 many times.
    for _ <- 1..100 do
      Exqlite.LRU.set(Exqlite.LRU, key, orphan)
      BinaryLRU.flush(mem)

      reader = Task.async(fn -> CacheChain.get(cc, key) end)
      deleter = Task.async(fn -> CacheChain.delete(cc, key) end)

      Task.await(reader)
      Task.await(deleter)

      # Wait until both finish: either delete ran second (both tiers nil), or get ran
      # second and read nil from both tiers. In neither case can orphan survive.
      if CacheChain.peek(cc, key) != nil do
        # Reader could only have finished before deleter if deleter ran after, so a non-nil
        # entry here means a TOCTOU resurrection happened.
        flunk(
          "orphan survived concurrent get/2 and delete/2: #{inspect(CacheChain.peek(cc, key))}"
        )
      end
    end
  end

  test "put_async_invalidate/3 updates primary immediately and invalidates stale backing asynchronously",
       %{cc: cc, mem: mem} do
    key_cold = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa6", false]}
    key_stale = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa7", false]}
    key_newer = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa8", false]}
    orphan = %{"result" => %{"hash" => "0x000002bf33"}}
    canonical = %{"result" => %{"hash" => "0x0000081232"}}
    newer = %{"result" => %{"hash" => "0x0000126737"}}

    # Cold backing remains nil.
    CacheChain.put_async_invalidate(cc, key_cold, canonical)
    assert BinaryLRU.get(BinaryLRU.handle(mem), key_cold) == canonical
    assert Exqlite.LRU.get(Exqlite.LRU, key_cold) == nil

    # Stale orphan in backing is deleted asynchronously while primary immediately serves canonical.
    Exqlite.LRU.set(Exqlite.LRU, key_stale, orphan)
    CacheChain.put_async_invalidate(cc, key_stale, canonical)
    assert BinaryLRU.get(BinaryLRU.handle(mem), key_stale) == canonical
    assert wait_until(fn -> Exqlite.LRU.get(Exqlite.LRU, key_stale) == nil end)

    # Newer different value already in primary must not be clobbered.
    Exqlite.LRU.set(Exqlite.LRU, key_newer, orphan)
    CacheChain.put_async_invalidate(cc, key_newer, canonical)
    BinaryLRU.put(BinaryLRU.handle(mem), key_newer, newer)
    assert BinaryLRU.get(BinaryLRU.handle(mem), key_newer) == newer
  end

  defp wait_until(fun, timeout_ms \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(10)
        do_wait_until(fun, deadline)
      end
    end
  end
end
