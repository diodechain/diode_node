# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule RemoteChain.RPCCacheTest do
  use ExUnit.Case, async: false

  describe "normalize_args/3 for eth_getStorageAt" do
    test "uses short QUANTITY block encoding (Base rejects padded hex like 0x02f1cf00)" do
      # get_storage_many batch_call skips rpc/3; it must still run normalize_args.
      address = "0xda92764bb12e91010d132bcdd8e4a0270ee25fc9"
      slot = "0xc9f6766ee659edc5eddd04b71e82c56aa865e95b4ae66f7ebe9a16071844b44a"

      assert RemoteChain.RPCCache.normalize_args(Chains.Anvil, "eth_getStorageAt", [
               address,
               slot,
               49_401_600
             ]) == [address, slot, "0x2f1cf00"]
    end
  end

  describe "cache_key/3" do
    test "normalizes module, chain_id, and prefix to the same key" do
      params = ["0x2f313e4", false]
      method = "eth_getBlockByNumber"

      expected = {Chains.Anvil, method, params}

      assert RemoteChain.RPCCache.cache_key(Chains.Anvil, method, params) == expected

      assert RemoteChain.RPCCache.cache_key(Chains.Anvil.chain_id(), method, params) ==
               expected

      assert RemoteChain.RPCCache.cache_key(Chains.Anvil.chain_prefix(), method, params) ==
               expected
    end
  end

  describe "schedule_refresh/4" do
    setup do
      previous = :persistent_term.get({RemoteChain.RPCCache, :refresh_debounce_ms}, :unset)
      RemoteChain.RPCCache.set_refresh_debounce_ms(50)

      on_exit(fn ->
        case previous do
          :unset -> :persistent_term.erase({RemoteChain.RPCCache, :refresh_debounce_ms})
          ms -> RemoteChain.RPCCache.set_refresh_debounce_ms(ms)
        end
      end)

      :ok
    end

    test "debounces refresh to one execution per window under burst load" do
      parent = self()
      ref = make_ref()
      params = ["0x#{System.unique_integer([:positive])}", false]

      fun = fn -> send(parent, {:refreshed, ref}) end

      for _ <- 1..20 do
        RemoteChain.RPCCache.schedule_refresh(
          Chains.Anvil,
          "eth_getBlockByNumber",
          params,
          fun
        )
      end

      assert_receive {:refreshed, ^ref}, 200
      refute_receive {:refreshed, ^ref}, 80
    end

    test "allows another refresh after the debounce window" do
      parent = self()
      ref = make_ref()
      params = ["0x#{System.unique_integer([:positive])}", false]
      fun = fn -> send(parent, {:refreshed, ref}) end

      RemoteChain.RPCCache.schedule_refresh(Chains.Anvil, "eth_getBlockByNumber", params, fun)
      assert_receive {:refreshed, ^ref}, 200

      Process.sleep(60)

      RemoteChain.RPCCache.schedule_refresh(Chains.Anvil, "eth_getBlockByNumber", params, fun)
      assert_receive {:refreshed, ^ref}, 200
    end
  end

  describe "inject_block_header/4" do
    defp full_header do
      %{
        "hash" => "0x1111111111111111111111111111111111111111111111111111111111111111",
        "nonce" => "0x0000000000000000",
        "miner" => "0x2222222222222222222222222222222222222222",
        "number" => "0x64",
        "parentHash" => "0x3333333333333333333333333333333333333333333333333333333333333333",
        "stateRoot" => "0x4444444444444444444444444444444444444444444444444444444444444444",
        "timestamp" => "0x66b3d350",
        "transactionsRoot" => "0x5555555555555555555555555555555555555555555555555555555555555555"
      }
    end

    defp block_key(chain, hex_block) do
      RemoteChain.RPCCache.cache_key(chain, "eth_getBlockByNumber", [hex_block, false])
    end

    test "stores the announced header under the eth_getBlockByNumber cache key" do
      cache = Lru.new(10)

      cache = RemoteChain.RPCCache.inject_block_header(cache, Chains.Anvil, 100, full_header())

      assert %{"result" => block} = RemoteChain.Cache.get(cache, block_key(Chains.Anvil, "0x64"))
      assert block["hash"] == full_header()["hash"]
      # Shape parity with eth_getBlockByNumber(n, false) responses.
      assert block["transactions"] == []
      assert block["uncles"] == []
    end

    test "keeps transactions/uncles when the provider includes them" do
      cache = Lru.new(10)
      header = Map.merge(full_header(), %{"transactions" => ["0xtx"], "uncles" => ["0xu"]})

      cache = RemoteChain.RPCCache.inject_block_header(cache, Chains.Anvil, 100, header)

      assert %{"result" => block} = RemoteChain.Cache.get(cache, block_key(Chains.Anvil, "0x64"))
      assert block["transactions"] == ["0xtx"]
      assert block["uncles"] == ["0xu"]
    end

    test "skips nil headers (number-only announcements)" do
      cache = Lru.new(10)
      cache = RemoteChain.RPCCache.inject_block_header(cache, Chains.Anvil, 100, nil)
      assert RemoteChain.Cache.get(cache, block_key(Chains.Anvil, "0x64")) == nil
    end

    test "skips headers missing a required field" do
      cache = Lru.new(10)
      header = Map.delete(full_header(), "stateRoot")

      cache = RemoteChain.RPCCache.inject_block_header(cache, Chains.Anvil, 100, header)

      assert RemoteChain.Cache.get(cache, block_key(Chains.Anvil, "0x64")) == nil
    end

    test "skips headers whose number does not match the announced block" do
      cache = Lru.new(10)

      cache = RemoteChain.RPCCache.inject_block_header(cache, Chains.Anvil, 101, full_header())

      assert RemoteChain.Cache.get(cache, block_key(Chains.Anvil, "0x64")) == nil
    end

    test "requires minerSignature for diode chains" do
      cache = Lru.new(10)

      cache = RemoteChain.RPCCache.inject_block_header(cache, Chains.Diode, 100, full_header())
      assert RemoteChain.Cache.get(cache, block_key(Chains.Diode, "0x64")) == nil

      header = Map.put(full_header(), "minerSignature", "0xabc")
      cache = RemoteChain.RPCCache.inject_block_header(cache, Chains.Diode, 100, header)
      assert %{"result" => _} = RemoteChain.Cache.get(cache, block_key(Chains.Diode, "0x64"))
    end

    test "skips OasisSapphire because newHeads hash differs from eth_getBlockByNumber" do
      cache = Lru.new(10)

      cache =
        RemoteChain.RPCCache.inject_block_header(cache, Chains.OasisSapphire, 100, full_header())

      assert RemoteChain.Cache.get(cache, block_key(Chains.OasisSapphire, "0x64")) == nil
    end
  end

  describe "handle_info({{NodeProxy, _}, :block_number, n, header})" do
    setup do
      previous = RemoteChain.RPCCache.optimistic_caching?()
      RemoteChain.RPCCache.set_optimistic_caching(false)
      on_exit(fn -> RemoteChain.RPCCache.set_optimistic_caching(previous) end)
      :ok
    end

    test "primes the block cache from the NodeProxy notification" do
      # Regression for EdgeV2 crashes (MatchError in
      # RemoteChain.Edge.get_block_header/2): providers announce new blocks
      # via newHeads slightly before serving them over eth_getBlockByNumber.
      # The notification must prime the cache so subscriber fetches for the
      # just-announced block are cache hits and never observe a nil result.
      cache = Lru.new(10)
      {:ok, pid} = GenServer.start_link(RemoteChain.RPCCache, {Chains.Anvil, cache})

      header = %{
        "hash" => "0x1111111111111111111111111111111111111111111111111111111111111111",
        "nonce" => "0x0000000000000000",
        "miner" => "0x2222222222222222222222222222222222222222",
        "number" => "0x64",
        "parentHash" => "0x3333333333333333333333333333333333333333333333333333333333333333",
        "stateRoot" => "0x4444444444444444444444444444444444444444444444444444444444444444",
        "timestamp" => "0x66b3d350",
        "transactionsRoot" => "0x5555555555555555555555555555555555555555555555555555555555555555"
      }

      send(pid, {{RemoteChain.NodeProxy, Chains.Anvil}, :block_number, 100, header})

      state = :sys.get_state(pid)
      assert state.block_number == 100

      key = RemoteChain.RPCCache.cache_key(Chains.Anvil, "eth_getBlockByNumber", ["0x64", false])
      assert %{"result" => block} = RemoteChain.Cache.get(state.cache, key)
      assert block["hash"] == header["hash"]
      assert block["transactions"] == []
    end

    test "still updates block_number when the header is nil" do
      cache = Lru.new(10)
      {:ok, pid} = GenServer.start_link(RemoteChain.RPCCache, {Chains.Anvil, cache})

      send(pid, {{RemoteChain.NodeProxy, Chains.Anvil}, :block_number, 100, nil})

      state = :sys.get_state(pid)
      assert state.block_number == 100

      key = RemoteChain.RPCCache.cache_key(Chains.Anvil, "eth_getBlockByNumber", ["0x64", false])
      assert RemoteChain.Cache.get(state.cache, key) == nil
    end

    test "updates block_number for OasisSapphire without priming cache from newHeads" do
      cache = Lru.new(10)
      {:ok, pid} = GenServer.start_link(RemoteChain.RPCCache, {Chains.OasisSapphire, cache})

      header = %{
        "hash" => "0x1111111111111111111111111111111111111111111111111111111111111111",
        "nonce" => "0x0000000000000000",
        "miner" => "0x2222222222222222222222222222222222222222",
        "number" => "0x64",
        "parentHash" => "0x3333333333333333333333333333333333333333333333333333333333333333",
        "stateRoot" => "0x4444444444444444444444444444444444444444444444444444444444444444",
        "timestamp" => "0x66b3d350",
        "transactionsRoot" => "0x5555555555555555555555555555555555555555555555555555555555555555"
      }

      send(pid, {{RemoteChain.NodeProxy, Chains.OasisSapphire}, :block_number, 100, header})

      state = :sys.get_state(pid)
      assert state.block_number == 100

      key =
        RemoteChain.RPCCache.cache_key(Chains.OasisSapphire, "eth_getBlockByNumber", [
          "0x64",
          false
        ])

      assert RemoteChain.Cache.get(state.cache, key) == nil
    end

    test "caches latest block_number in persistent_term and clears it on reset_block_number" do
      cache = Lru.new(10)
      {:ok, pid} = GenServer.start_link(RemoteChain.RPCCache, {Chains.Anvil, cache})

      on_exit(fn -> RemoteChain.RPCCache.erase_cached_block_number(Chains.Anvil) end)

      send(pid, {{RemoteChain.NodeProxy, Chains.Anvil}, :block_number, 250, nil})
      _ = :sys.get_state(pid)
      assert RemoteChain.RPCCache.cached_block_number(Chains.Anvil) == 250

      GenServer.cast(pid, :reset_block_number)
      _ = :sys.get_state(pid)
      assert RemoteChain.RPCCache.cached_block_number(Chains.Anvil) == nil
    end
  end

  describe "should_refresh_cached?/4" do
    setup do
      prev = RemoteChain.RPCCache.cached_block_number(Chains.Base)
      RemoteChain.RPCCache.set_cached_block_number(Chains.Base, 1_000)

      on_exit(fn ->
        if is_integer(prev) do
          RemoteChain.RPCCache.set_cached_block_number(Chains.Base, prev)
        else
          RemoteChain.RPCCache.erase_cached_block_number(Chains.Base)
        end
      end)

      :ok
    end

    test "never refreshes eth_chainId" do
      refute RemoteChain.RPCCache.should_refresh_cached?(Chains.Base, "eth_chainId", [])
    end

    test "never refreshes non-empty eth_getCode results" do
      refute RemoteChain.RPCCache.should_refresh_cached?(
               Chains.Base,
               "eth_getCode",
               ["0x1234", "0x3e8"],
               %{"result" => "0x6080604052"}
             )

      assert RemoteChain.RPCCache.should_refresh_cached?(
               Chains.Base,
               "eth_getCode",
               ["0x1234", "0x3e8"],
               %{"result" => "0x"}
             )
    end

    test "stops refreshing pinned historical blocks older than 16 blocks" do
      # 1000 - 983 = 17 > 16 (immutable)
      refute RemoteChain.RPCCache.should_refresh_cached?(
               Chains.Base,
               "eth_getBlockByNumber",
               [Integer.to_string(983, 16) |> then(&("0x" <> &1)), false]
             )

      refute RemoteChain.RPCCache.should_refresh_cached?(
               Chains.Base,
               "eth_getStorageAt",
               ["0xaddr", "0xslot", "0x" <> Integer.to_string(900, 16)]
             )

      refute RemoteChain.RPCCache.should_refresh_cached?(
               Chains.Base,
               "eth_call",
               [%{to: "0xaddr", data: "0x"}, "0x" <> Integer.to_string(950, 16)]
             )
    end

    test "still refreshes blocks within the 16-block reorg window and non-pinned params" do
      # 1000 - 984 = 16 <= 16 (inside reorg window)
      assert RemoteChain.RPCCache.should_refresh_cached?(
               Chains.Base,
               "eth_getBlockByNumber",
               ["0x" <> Integer.to_string(984, 16), false]
             )

      assert RemoteChain.RPCCache.should_refresh_cached?(
               Chains.Base,
               "eth_call",
               [%{to: "0xaddr", data: "0x"}, "latest"]
             )
    end
  end

  describe "last_change_window/2" do
    test "scales blocks_per_hour and bucket by chain block interval" do
      # Base: 2s blocks -> 1800 blocks/hour, bucket of 6 blocks (12s)
      assert RemoteChain.RPCCache.last_change_window(Chains.Base, 107) == {102, 1_800}

      # Moonbeam: 6s blocks -> 600 blocks/hour, bucket of 2 blocks (12s)
      assert RemoteChain.RPCCache.last_change_window(Chains.Moonbeam, 107) == {106, 600}
    end
  end

  describe "should_spawn_optimistic_cache?/3" do
    test "skips spawning for non-Diode chains when the block is already cached" do
      cache = Lru.new(10)
      key = RemoteChain.RPCCache.cache_key(Chains.Base, "eth_getBlockByNumber", ["0x5f", false])

      assert RemoteChain.RPCCache.should_spawn_optimistic_cache?(cache, Chains.Base, 95)

      cache = RemoteChain.Cache.put(cache, key, %{"result" => %{"number" => "0x5f"}})
      refute RemoteChain.RPCCache.should_spawn_optimistic_cache?(cache, Chains.Base, 95)
    end

    test "always spawns for Diode chains so getblockheader2 can be cached" do
      cache = Lru.new(10)
      key = RemoteChain.RPCCache.cache_key(Chains.Diode, "eth_getBlockByNumber", ["0x5f", false])
      cache = RemoteChain.Cache.put(cache, key, %{"result" => %{"number" => "0x5f"}})

      assert RemoteChain.RPCCache.should_spawn_optimistic_cache?(cache, Chains.Diode, 95)
    end
  end

  describe "resolve_block/2" do
    setup do
      chain = Chains.DiodeDev

      case RemoteChain.RPCCache.whereis(chain) do
        nil ->
          cache = Lru.new(10)

          {:ok, pid} =
            GenServer.start_link(RemoteChain.RPCCache, {chain, cache},
              name: {:global, {RemoteChain.RPCCache, chain}}
            )

          send(pid, {{RemoteChain.NodeProxy, chain}, :block_number, 123, nil})
          _ = :sys.get_state(pid)

          on_exit(fn ->
            if Process.alive?(pid), do: GenServer.stop(pid)
          end)

          {:ok, chain: chain, block_number: 123}

        _pid ->
          {:ok, chain: chain, block_number: RemoteChain.RPCCache.block_number(chain)}
      end
    end

    test "resolves latest, pending, safe, and finalized tags to current block_number", %{
      chain: chain,
      block_number: block_number
    } do
      for tag <- ["latest", "pending", "safe", "finalized"] do
        assert RemoteChain.RPCCache.resolve_block(chain, tag) == block_number
      end
    end

    test "resolves earliest to 0", %{chain: chain} do
      assert RemoteChain.RPCCache.resolve_block(chain, "earliest") == 0
    end

    test "resolves integer and hex block numbers", %{chain: chain} do
      assert RemoteChain.RPCCache.resolve_block(chain, 42) == 42
      assert RemoteChain.RPCCache.resolve_block(chain, "0x64") == 100
    end

    test "throws :bad_request for invalid block tags", %{chain: chain} do
      for invalid <- ["invalid", nil, %{"blockHash" => "0x123"}, :unknown] do
        assert catch_throw(RemoteChain.RPCCache.resolve_block(chain, invalid)) == :bad_request
      end
    end
  end

  describe "reorg cache invalidation" do
    @hash_38 "0x00000cd11cf32e6632ab0e86d051575c9df5f1fa19ce616cf4406dd23b37e07d"
    @hash_39_orphan "0x000002bf3399ceea91b3e2ee66e325faef56c77b65c66d7e500c5cd1a36596fd"
    @hash_39_canon "0x0000081232f2ee449fd18d6aba50f119b7ac9babd3c71c801ddf3c11c0be484c"
    @hash_40_orphan "0x00001196cfb691a9c3fe044e3372d3f33db9e75e01c183b5e814ec95b75562c1"
    @hash_40_canon "0x000012673778ceaf2516f6495fa74155d71bc3ab949f58960a9e8d902466ac1f"
    @hash_41_canon "0x0000003105f45881c60059e2e49867888b52bbb31e07d4e48ed642bf431901b7"

    defp diode_hex(number), do: "0x" <> (Integer.to_string(number, 16) |> String.downcase())

    defp diode_header(number, hash, parent_hash) do
      %{
        "hash" => hash,
        "nonce" => "0x0000000000000000",
        "miner" => "0x2222222222222222222222222222222222222222",
        "minerSignature" => "0xabc",
        "number" => diode_hex(number),
        "parentHash" => parent_hash,
        "stateRoot" => "0x4444444444444444444444444444444444444444444444444444444444444444",
        "timestamp" => "0x66b3d350",
        "transactionsRoot" => "0x5555555555555555555555555555555555555555555555555555555555555555"
      }
    end

    defp peek_cache(%CacheChain{} = c, key), do: CacheChain.peek(c, key)
    defp peek_cache(c, key), do: RemoteChain.Cache.get(c, key)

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

    defp diode_block_key(number) do
      RemoteChain.RPCCache.cache_key(
        Chains.Diode,
        "eth_getBlockByNumber",
        [diode_hex(number), false]
      )
    end

    setup do
      dir =
        Path.join(System.tmp_dir!(), "rpc_cache_reorg_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      db_path = Path.join(dir, "lru.sq3")

      # Register directory cleanup before starting Exqlite.LRU so LIFO on_exit stops SQLite first.
      on_exit(fn ->
        Debouncer.cancel_all()
        Debouncer.sync()
        File.rm_rf!(dir)
      end)

      if Process.whereis(Exqlite.LRU) == nil do
        start_supervised!({Exqlite.LRU, file_path: db_path})
      end

      {cache, cache_pid} =
        case RemoteChain.RPCCache.whereis(Chains.Diode) do
          nil ->
            mem_name = :"rpc_cache_reorg_mem_#{System.unique_integer([:positive])}"
            start_supervised!({BinaryLRU, [name: mem_name, max_memory_size: 1_000_000]})
            cc = CacheChain.new(BinaryLRU.handle(mem_name), %Exqlite.LRU{})

            {:ok, pid} =
              GenServer.start_link(RemoteChain.RPCCache, {Chains.Diode, cc},
                name: {:global, {RemoteChain.RPCCache, Chains.Diode}}
              )

            on_exit(fn ->
              if Process.alive?(pid), do: GenServer.stop(pid)
            end)

            {cc, pid}

          pid ->
            existing_cache = GenServer.call(pid, :cache)

            on_exit(fn ->
              for num <- [12_046_239, 12_046_240, 12_046_241], with_tx <- [false, true] do
                key =
                  RemoteChain.RPCCache.cache_key(
                    Chains.Diode,
                    "eth_getBlockByNumber",
                    [diode_hex(num), with_tx]
                  )

                RemoteChain.Cache.delete(existing_cache, key)
              end
            end)

            {existing_cache, pid}
        end

      {:ok, cache: cache, cache_pid: cache_pid}
    end

    test "2-block reorg evicts stale parent immediately instead of waiting for 5m debouncer", %{
      cache: cache
    } do
      # Prime 12046239 (orphan) and 12046240 (orphan pointing at 39 orphan).
      b39_orphan = %{"result" => diode_header(12_046_239, @hash_39_orphan, @hash_38)}
      b40_orphan = %{"result" => diode_header(12_046_240, @hash_40_orphan, @hash_39_orphan)}
      b40_canon = %{"result" => diode_header(12_046_240, @hash_40_canon, @hash_39_canon)}
      h41_canon = diode_header(12_046_241, @hash_41_canon, @hash_40_canon)

      RemoteChain.Cache.put(cache, diode_block_key(12_046_239), b39_orphan)
      RemoteChain.Cache.put(cache, diode_block_key(12_046_240), b40_orphan)

      # Reading 12046240 (orphan) arms the 5-minute debouncer for parent 12046239 with orphan hash.
      RemoteChain.RPCCache.maybe_validate_parent_block_cache(
        b40_orphan,
        "eth_getBlockByNumber",
        Chains.Diode
      )

      debounce_key =
        {RemoteChain.RPCCache, :validate_parent_block_cache, 12_046_239, @hash_39_orphan,
         Chains.Diode}

      Debouncer.await(debounce_key)
      assert RemoteChain.Cache.get(cache, diode_block_key(12_046_239)) == b39_orphan

      # Second call within the 5m window must NOT queue a trailing-edge replay (immediate2).
      RemoteChain.RPCCache.maybe_validate_parent_block_cache(
        b40_orphan,
        "eth_getBlockByNumber",
        Chains.Diode
      )

      Debouncer.sync()
      assert {_calltime, nil, _timeout} = :sys.get_state(Debouncer).events[debounce_key]

      # 12046241 arrives via newHeads pointing to canonical 12046240: stale 12046240 must be evicted.
      RemoteChain.RPCCache.inject_block_header(cache, Chains.Diode, 12_046_241, h41_canon)
      assert peek_cache(cache, diode_block_key(12_046_240)) == nil

      # Canonical 12046240 is read, pointing to canonical 12046239: stale 12046239 MUST be evicted
      # immediately and NOT suppressed by the debouncer armed for @hash_39_orphan.
      RemoteChain.RPCCache.maybe_validate_parent_block_cache(
        b40_canon,
        "eth_getBlockByNumber",
        Chains.Diode
      )

      Debouncer.await(
        {RemoteChain.RPCCache, :validate_parent_block_cache, 12_046_239, @hash_39_canon,
         Chains.Diode}
      )

      assert peek_cache(cache, diode_block_key(12_046_239)) == nil
    end

    test "inject_block_header checks parent without promoting into Exqlite.LRU", %{
      cache: cache
    } do
      b39_canon = %{"result" => diode_header(12_046_239, @hash_39_canon, @hash_38)}
      h40_canon = diode_header(12_046_240, @hash_40_canon, @hash_39_canon)

      RemoteChain.Cache.put(cache, diode_block_key(12_046_239), b39_canon)
      assert Exqlite.LRU.get(Exqlite.LRU, diode_block_key(12_046_239)) == nil

      RemoteChain.RPCCache.inject_block_header(cache, Chains.Diode, 12_046_240, h40_canon)
      assert Exqlite.LRU.get(Exqlite.LRU, diode_block_key(12_046_239)) == nil
      assert Exqlite.LRU.get(Exqlite.LRU, diode_block_key(12_046_240)) == nil
    end

    test "invalidate_mismatched_parent evicts both with_transactions false and true entries", %{
      cache: cache
    } do
      b39_orphan = %{"result" => diode_header(12_046_239, @hash_39_orphan, @hash_38)}

      key_false = diode_block_key(12_046_239)

      key_true =
        RemoteChain.RPCCache.cache_key(
          Chains.Diode,
          "eth_getBlockByNumber",
          [diode_hex(12_046_239), true]
        )

      RemoteChain.Cache.put(cache, key_false, b39_orphan)
      RemoteChain.Cache.put(cache, key_true, b39_orphan)

      RemoteChain.RPCCache.invalidate_mismatched_parent(
        cache,
        Chains.Diode,
        12_046_240,
        @hash_39_canon
      )

      assert peek_cache(cache, key_false) == nil
      assert peek_cache(cache, key_true) == nil
    end

    test "invalidate_mismatched_parent async_backing evicts cold backing entries for both with_tx values",
         %{cache: cache} do
      b39_orphan = %{"result" => diode_header(12_046_239, @hash_39_orphan, @hash_38)}
      key_false = diode_block_key(12_046_239)

      key_true =
        RemoteChain.RPCCache.cache_key(
          Chains.Diode,
          "eth_getBlockByNumber",
          [diode_hex(12_046_239), true]
        )

      # Seed only the backing tier (simulating BinaryLRU eviction/cold memory tier).
      Exqlite.LRU.set(Exqlite.LRU, key_false, b39_orphan)
      Exqlite.LRU.set(Exqlite.LRU, key_true, b39_orphan)
      RemoteChain.Cache.delete(cache.a, key_false)
      RemoteChain.Cache.delete(cache.a, key_true)

      RemoteChain.RPCCache.invalidate_mismatched_parent(
        cache,
        Chains.Diode,
        12_046_240,
        @hash_39_canon,
        async_backing: true
      )

      assert wait_until(fn ->
               Exqlite.LRU.get(Exqlite.LRU, key_false) == nil and
                 Exqlite.LRU.get(Exqlite.LRU, key_true) == nil
             end)
    end

    test "malformed block number in RPC reply does not crash RPCCache", %{
      cache: cache,
      cache_pid: cache_pid
    } do
      req_id = make_ref()
      params = [diode_hex(12_046_240), false]
      method = "eth_getBlockByNumber"
      bad_reply = %{"result" => %{"number" => "0xnothex", "parentHash" => @hash_39_canon}}

      :sys.replace_state(cache_pid, fn state ->
        col = :gen_server.reqids_add(req_id, {method, params}, state.request_collection)
        %{state | request_collection: col, request_rpc: %{{method, params} => {0, MapSet.new()}}}
      end)

      send(cache_pid, {[:alias | req_id], bad_reply})
      _ = :sys.get_state(cache_pid)
      assert Process.alive?(cache_pid)

      assert RemoteChain.RPCCache.maybe_validate_parent_block_cache(
               bad_reply,
               "eth_getBlockByNumber",
               Chains.Diode
             ) == bad_reply

      bad_header =
        Map.put(diode_header(12_046_240, @hash_40_canon, @hash_39_canon), "number", "0xnothex")

      assert RemoteChain.RPCCache.inject_block_header(cache, Chains.Diode, 12_046_240, bad_header) ==
               cache
    end

    test "background refresh reply overwrites stale block and evicts mismatched parent", %{
      cache: cache,
      cache_pid: cache_pid
    } do
      b39_orphan = %{"result" => diode_header(12_046_239, @hash_39_orphan, @hash_38)}
      b39_canon = %{"result" => diode_header(12_046_239, @hash_39_canon, @hash_38)}
      b40_orphan = %{"result" => diode_header(12_046_240, @hash_40_orphan, @hash_39_orphan)}
      b40_canon = %{"result" => diode_header(12_046_240, @hash_40_canon, @hash_39_canon)}

      RemoteChain.Cache.put(cache, diode_block_key(12_046_239), b39_orphan)
      RemoteChain.Cache.put(cache, diode_block_key(12_046_240), b40_orphan)

      # Inject a synthetic pending refresh request into RPCCache for canonical 12046240.
      req_id = make_ref()
      params = [diode_hex(12_046_240), false]
      method = "eth_getBlockByNumber"

      :sys.replace_state(cache_pid, fn state ->
        col = :gen_server.reqids_add(req_id, {method, params}, state.request_collection)
        %{state | request_collection: col, request_rpc: %{{method, params} => {0, MapSet.new()}}}
      end)

      send(cache_pid, {[:alias | req_id], b40_canon})
      _ = :sys.get_state(cache_pid)

      # Both 12046240 is updated to canonical AND stale parent 12046239 is evicted.
      assert peek_cache(cache, diode_block_key(12_046_240)) == b40_canon
      assert peek_cache(cache, diode_block_key(12_046_239)) == nil

      # Direct overwrite of an already-cached block (e.g. refresh of 12046239) replaces the orphan.
      RemoteChain.Cache.put(cache, diode_block_key(12_046_239), b39_orphan)
      RemoteChain.Cache.put(cache, diode_block_key(12_046_239), b39_canon)
      assert peek_cache(cache, diode_block_key(12_046_239)) == b39_canon
    end
  end
end
