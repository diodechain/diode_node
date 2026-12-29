# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule BinaryLRUTest do
  use ExUnit.Case

  test "base" do
    lru = BinaryLRU.new(:test_base, 10)
    assert BinaryLRU.size(lru) == 0

    BinaryLRU.insert(lru, "key", "value")
    assert BinaryLRU.size(lru) == 1

    assert BinaryLRU.get(lru, "key") == "value"

    assert BinaryLRU.fetch(lru, "nothing", fn -> "zzzz" end) == "zzzz"
    assert BinaryLRU.get(lru, "nothing") == "zzzz"
  end

  test "limit #1" do
    lru = BinaryLRU.new(:test_limit1, 3)
    assert BinaryLRU.size(lru) == 0

    BinaryLRU.insert(lru, "a", "avalue")
    BinaryLRU.insert(lru, "b", "bvalue")
    BinaryLRU.insert(lru, "c", "cvalue")

    assert BinaryLRU.memory_size(lru) == 0
    assert BinaryLRU.size(lru) == 0
  end

  test "limit #2" do
    lru = BinaryLRU.new(:test_limit2, 20)
    assert BinaryLRU.size(lru) == 0

    BinaryLRU.insert(lru, "a", "avalue")
    BinaryLRU.insert(lru, "b", "bvalue")
    BinaryLRU.insert(lru, "c", "cvalue")

    assert BinaryLRU.memory_size(lru) == 18
    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.get(lru, "a") == nil
    assert BinaryLRU.get(lru, "b") == "bvalue"
    assert BinaryLRU.get(lru, "c") == "cvalue"

    BinaryLRU.insert(lru, "d", "dvalue")

    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.get(lru, "a") == nil
    assert BinaryLRU.get(lru, "b") == nil
    assert BinaryLRU.get(lru, "c") == "cvalue"
    assert BinaryLRU.get(lru, "d") == "dvalue"
  end

  test "repeat" do
    lru = BinaryLRU.new(:test_repeat, 50)
    assert BinaryLRU.size(lru) == 0

    BinaryLRU.insert(lru, "a", "avalue")
    BinaryLRU.insert(lru, "b", "bvalue")
    BinaryLRU.insert(lru, "c", "cvalue")

    assert BinaryLRU.size(lru) == 3
    assert BinaryLRU.get(lru, "a") == "avalue"
    assert BinaryLRU.get(lru, "b") == "bvalue"
    assert BinaryLRU.get(lru, "c") == "cvalue"

    BinaryLRU.insert(lru, "a", "avalue2")

    assert BinaryLRU.size(lru) == 3
    assert BinaryLRU.get(lru, "a") == "avalue2"
    assert BinaryLRU.get(lru, "b") == "bvalue"
    assert BinaryLRU.get(lru, "c") == "cvalue"

    BinaryLRU.delete(lru, "a")
    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.get(lru, "a") == nil

    BinaryLRU.insert(lru, "a", "avalue3")
    assert BinaryLRU.size(lru) == 3
    assert BinaryLRU.get(lru, "a") == "avalue3"
  end

  test "overwrite updates memory_size accurately and skips stale queue entries on eviction" do
    a_small = "a1"
    a_large = "a_much_longer_value_1234567890"
    b_val = "bval"
    c_val = "cval"

    a_small_size = byte_size(:zlib.zip(<<0, a_small::binary>>))
    a_large_size = byte_size(:zlib.zip(<<0, a_large::binary>>))
    b_size = byte_size(:zlib.zip(<<0, b_val::binary>>))
    c_size = byte_size(:zlib.zip(<<0, c_val::binary>>))

    lru = BinaryLRU.new(:test_overwrite_accounting, a_large_size + b_size)

    BinaryLRU.insert(lru, "a", a_small)
    BinaryLRU.insert(lru, "b", b_val)
    assert BinaryLRU.memory_size(lru) == a_small_size + b_size

    # Overwriting with larger value updates size without leaking old size.
    BinaryLRU.insert(lru, "a", a_large)
    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.memory_size(lru) == a_large_size + b_size
    assert BinaryLRU.get(lru, "a") == a_large

    # Overwriting with identical value is a no-op for memory_size and size.
    BinaryLRU.insert(lru, "a", a_large)
    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.memory_size(lru) == a_large_size + b_size

    # Overwriting with smaller value decreases memory_size accurately.
    BinaryLRU.insert(lru, "a", a_small)
    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.memory_size(lru) == a_small_size + b_size
    assert BinaryLRU.get(lru, "a") == a_small

    # Grow back to max, then insert "c"; stale queue entries for "a" must not
    # evict the newest "a" or double-subtract its size.
    BinaryLRU.insert(lru, "a", a_large)
    assert BinaryLRU.memory_size(lru) == a_large_size + b_size

    BinaryLRU.insert(lru, "c", c_val)
    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.memory_size(lru) == a_large_size + c_size
    assert BinaryLRU.get(lru, "b") == nil
    assert BinaryLRU.get(lru, "a") == a_large
    assert BinaryLRU.get(lru, "c") == c_val
  end

  test "delete/2 removes the key synchronously" do
    lru = BinaryLRU.new(:test_sync_delete, 1_000)
    BinaryLRU.insert(lru, "k", "v")
    assert BinaryLRU.get(lru, "k") == "v"

    BinaryLRU.delete(lru, "k")
    assert BinaryLRU.get(lru, "k") == nil
  end

  test "huge keys keep GenServer process memory bounded" do
    lru = BinaryLRU.new(:test_huge_keys, 1_000_000)
    pid = Process.whereis(:test_huge_keys)

    for i <- 1..200 do
      big_key = {i, String.duplicate("x", 10_000)}
      BinaryLRU.put(lru, big_key, "ok")
    end

    # Flush casts and force GC before measuring GenServer memory
    assert BinaryLRU.size(lru) == 200
    :erlang.garbage_collect(pid)
    {:memory, memory_bytes} = Process.info(pid, :memory)

    # Raw keys alone would total > 2 MB; SHA-256 hashed keys stay well below 250 KB
    assert memory_bytes < 250_000
    assert BinaryLRU.get(lru, {1, String.duplicate("x", 10_000)}) == "ok"
  end

  test "delete then reinsert then evict maintains exact size accounting" do
    a_size = byte_size(:zlib.zip(<<0, "avalue"::binary>>))
    b_size = byte_size(:zlib.zip(<<0, "bvalue"::binary>>))
    a2_size = byte_size(:zlib.zip(<<0, "avalue2"::binary>>))
    c_size = byte_size(:zlib.zip(<<0, "cvalue"::binary>>))

    lru = BinaryLRU.new(:test_delete_reinsert_evict, b_size + a2_size)

    BinaryLRU.insert(lru, "a", "avalue")
    BinaryLRU.insert(lru, "b", "bvalue")
    assert BinaryLRU.memory_size(lru) == a_size + b_size

    BinaryLRU.delete(lru, "a")
    assert BinaryLRU.memory_size(lru) == b_size
    assert BinaryLRU.size(lru) == 1

    BinaryLRU.insert(lru, "a", "avalue2")
    assert BinaryLRU.memory_size(lru) == b_size + a2_size
    assert BinaryLRU.size(lru) == 2

    # Inserting "c" pushes over limit; stale queue entry for deleted "a" must be
    # skipped without evicting the newer "a" or double-subtracting its size.
    BinaryLRU.insert(lru, "c", "cvalue")
    # Call size/memory_size first to ensure the async :put cast and eviction ran
    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.memory_size(lru) == a2_size + c_size
    assert BinaryLRU.get(lru, "b") == nil
    assert BinaryLRU.get(lru, "a") == "avalue2"
    assert BinaryLRU.get(lru, "c") == "cvalue"
  end

  test "concurrent fetch executes loader once for the same key" do
    lru = BinaryLRU.new(:test_single_flight, 10_000)
    counter = :atomics.new(1, [])

    tasks =
      for _ <- 1..10 do
        Task.async(fn ->
          BinaryLRU.fetch(lru, "shared_key", fn ->
            :atomics.add(counter, 1, 1)
            Process.sleep(50)
            "computed"
          end)
        end)
      end

    results = Task.await_many(tasks, 5_000)

    assert Enum.all?(results, &(&1 == "computed"))
    assert :atomics.get(counter, 1) == 1
  end

  test "stale put cast after flush or replace does not inflate memory_size" do
    b_size = byte_size(:zlib.zip(<<0, "bvalue"::binary>>))
    c_size = byte_size(:zlib.zip(<<0, "cvalue"::binary>>))
    a2_size = byte_size(:zlib.zip(<<0, "avalue2"::binary>>))

    lru = BinaryLRU.new(:test_stale_put, c_size + a2_size)
    pid = Process.whereis(:test_stale_put)

    BinaryLRU.insert(lru, "a", "avalue")
    assert BinaryLRU.size(lru) == 1

    hashed_a = :crypto.hash(:sha256, :erlang.term_to_binary("a"))
    [{^hashed_a, stale_seq, stale_data, true}] = :ets.lookup(lru.ets_table, hashed_a)
    stale_size = byte_size(stale_data)

    BinaryLRU.flush(lru)
    assert BinaryLRU.size(lru) == 0
    assert BinaryLRU.memory_size(lru) == 0

    # Simulate a :put cast arriving after flush removed the ETS entry
    GenServer.cast(pid, {:put, hashed_a, stale_seq, stale_size})
    assert BinaryLRU.size(lru) == 0
    assert BinaryLRU.memory_size(lru) == 0

    # Subsequent inserts must account accurately and not evict prematurely
    BinaryLRU.insert(lru, "b", "bvalue")
    BinaryLRU.insert(lru, "c", "cvalue")
    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.memory_size(lru) == b_size + c_size
    assert BinaryLRU.get(lru, "b") == "bvalue"
    assert BinaryLRU.get(lru, "c") == "cvalue"

    # Simulate a stale :put cast arriving after key "a" was replaced with a newer seq
    BinaryLRU.insert(lru, "a", "avalue2")
    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.memory_size(lru) == c_size + a2_size

    GenServer.cast(pid, {:put, hashed_a, stale_seq, stale_size})
    assert BinaryLRU.size(lru) == 2
    assert BinaryLRU.memory_size(lru) == c_size + a2_size
    assert BinaryLRU.get(lru, "a") == "avalue2"
  end

  test "delete before put cast does not undercount memory_size" do
    lru = BinaryLRU.new(:test_delete_before_put, 100)
    pid = Process.whereis(:test_delete_before_put)

    hashed_k = :crypto.hash(:sha256, :erlang.term_to_binary("raced"))
    seq = :erlang.unique_integer([:monotonic])
    data = :zlib.zip(<<0, "raced_value"::binary>>)
    data_size = byte_size(data)

    # Simulate do_put inserting into ETS (accounted? = false) before its :put cast arrives
    assert true = :ets.insert_new(lru.ets_table, {hashed_k, seq, data, false})

    # :delete runs before :put
    GenServer.cast(pid, {:delete, hashed_k})
    GenServer.cast(pid, {:put, hashed_k, seq, data_size})

    assert BinaryLRU.size(lru) == 0
    assert BinaryLRU.memory_size(lru) == 0
    assert BinaryLRU.get(lru, "raced") == nil

    # Subsequent puts track exact compressed byte size without negative drift
    after_size = byte_size(:zlib.zip(<<0, "after"::binary>>))
    BinaryLRU.insert(lru, "after", "after")
    assert BinaryLRU.size(lru) == 1
    assert BinaryLRU.memory_size(lru) == after_size
  end

  test "put_if_absent/3 inserts on miss and does not overwrite existing key" do
    lru = BinaryLRU.new(:test_put_if_absent, 1_000)

    assert BinaryLRU.put_if_absent(lru, "k", "first") == "first"
    assert BinaryLRU.get(lru, "k") == "first"

    assert BinaryLRU.put_if_absent(lru, "k", "second") == "second"
    assert BinaryLRU.get(lru, "k") == "first"
  end
end
