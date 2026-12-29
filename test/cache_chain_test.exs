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
end
