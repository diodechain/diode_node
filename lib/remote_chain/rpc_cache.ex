# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule RemoteChain.RPCCache do
  use GenServer, restart: :permanent
  require Logger
  alias DiodeClient.{Base16, Hash, Rlp, Rlpx}
  alias RemoteChain.{Cache, NodeProxy, RPCCache}
  @default_timeout 25_000

  defstruct [
    :chain,
    :cache,
    :block_number,
    :request_rpc,
    :request_from,
    :request_collection,
    :block_number_requests
  ]

  @refresh_debounce_ms :timer.seconds(10)
  @reorg_window 16

  def start_link([chain, cache]) do
    chain = normalize_chain(chain)
    GenServer.start_link(__MODULE__, {chain, cache}, name: name(chain), hibernate_after: 5_000)
  end

  @impl true
  def init({chain, cache}) do
    {:ok,
     %__MODULE__{
       chain: chain,
       cache: cache,
       block_number: nil,
       request_rpc: %{},
       request_from: %{},
       request_collection: :gen_server.reqids_new(),
       block_number_requests: []
     }}
  end

  def optimistic_caching?() do
    :persistent_term.get({__MODULE__, :optimistic_caching}, true)
  end

  def set_optimistic_caching(bool) do
    :persistent_term.put({__MODULE__, :optimistic_caching}, bool)
  end

  def refresh_debounce_ms do
    :persistent_term.get({__MODULE__, :refresh_debounce_ms}, @refresh_debounce_ms)
  end

  def set_refresh_debounce_ms(ms) when is_integer(ms) and ms > 0 do
    :persistent_term.put({__MODULE__, :refresh_debounce_ms}, ms)
  end

  @doc false
  def cache_key(chain, method, params) do
    {normalize_chain(chain), method, params}
  end

  @doc false
  def schedule_refresh(chain, method, params, fun \\ nil) do
    chain = normalize_chain(chain)

    fun =
      fun ||
        fn ->
          GenServer.cast(name(chain), {:refresh, method, params})
        end

    Debouncer.immediate2(
      {__MODULE__, :refresh, chain, method, params},
      fun,
      refresh_debounce_ms()
    )
  end

  @doc false
  def cached_block_number(chain) do
    :persistent_term.get({__MODULE__, :block_number, normalize_chain(chain)}, nil)
  end

  @doc false
  def set_cached_block_number(chain, block_number)
      when is_integer(block_number) do
    :persistent_term.put({__MODULE__, :block_number, normalize_chain(chain)}, block_number)
  end

  @doc false
  def erase_cached_block_number(chain) do
    :persistent_term.erase({__MODULE__, :block_number, normalize_chain(chain)})
  end

  @doc false
  def should_refresh_cached?(chain, method, params, result \\ nil)

  def should_refresh_cached?(_chain, "eth_chainId", _params, _result), do: false

  def should_refresh_cached?(_chain, "eth_getCode", _params, %{"result" => code})
      when is_binary(code) and code not in ["", "0x"],
      do: false

  def should_refresh_cached?(chain, method, params, _result) do
    case pinned_block_number(method, params) do
      nil ->
        true

      block_num ->
        case cached_block_number(chain) do
          current when is_integer(current) -> current - block_num <= @reorg_window
          _ -> true
        end
    end
  end

  defp pinned_block_number("eth_getBlockByNumber", [block, _with_tx]),
    do: parse_pinned_block(block)

  defp pinned_block_number("eth_getStorageAt", [_addr, _slot, block]),
    do: parse_pinned_block(block)

  defp pinned_block_number("eth_call", [_opts, block]),
    do: parse_pinned_block(block)

  defp pinned_block_number("eth_getBalance", [_addr, block]),
    do: parse_pinned_block(block)

  defp pinned_block_number("eth_getTransactionCount", [_addr, block]),
    do: parse_pinned_block(block)

  defp pinned_block_number("eth_getCode", [_addr, block]),
    do: parse_pinned_block(block)

  defp pinned_block_number("eth_getStorage", [_addr, block]),
    do: parse_pinned_block(block)

  defp pinned_block_number(_method, _params), do: nil

  defp parse_pinned_block(block) when is_integer(block), do: block

  defp parse_pinned_block("0x" <> hex) do
    case Integer.parse(hex, 16) do
      {num, ""} -> num
      _ -> nil
    end
  end

  defp parse_pinned_block(_), do: nil

  defp normalize_chain(chain), do: RemoteChain.chainimpl(chain)

  def whereis(chain) do
    case :global.whereis_name({__MODULE__, RemoteChain.chainimpl(chain)}) do
      :undefined -> nil
      pid when is_pid(pid) -> pid
    end
  end

  def block_number(chain) do
    case GenServerDbg.call(name(chain), :block_number) do
      number when number != nil -> number
    end
  end

  @doc """
  Resets cached block number to nil. Used when the chain is restarted (e.g. anvil in tests)
  so the next block update from the chain reflects the fresh state.
  """
  def reset_block_number(chain) do
    if pid = whereis(chain) do
      GenServer.cast(pid, :reset_block_number)
    end
  end

  def get_block_by_number(chain, block \\ "latest", with_transactions \\ false) do
    rpc!(chain, "eth_getBlockByNumber", [block, with_transactions])
  end

  # Retrieves all storage slots for an address, only available on Diode
  def get_storage(chain, address, block \\ "latest")
      when chain in [Chains.Diode, Chains.DiodeDev, Chains.DiodeStaging, Chains.Anvil] do
    block = resolve_block(chain, block)

    # for storage requests we use the last change block as the base
    # any contract not using change tracking will suffer 240 blocks (one hour) of caching
    block = get_last_change(chain, address, block)
    rpc!(chain, "eth_getStorage", [address, Base16.encode(block)])
  end

  def get_storage_at(chain, address, slot, block \\ "latest") do
    block = resolve_block(chain, block)

    # for storage requests we use the last change block as the base
    # any contract not using change tracking will suffer 240 blocks (one hour) of caching
    block = get_last_change(chain, address, block)
    rpc!(chain, "eth_getStorageAt", [address, slot, block])
  end

  def get_storage_many(chain, address, slots, block \\ "latest") do
    chain = normalize_chain(chain)
    block = resolve_block(chain, block)

    # for storage requests we use the last change block as the base
    # any contract not using change tracking will suffer 240 blocks (one hour) of caching
    block = get_last_change(chain, address, block)

    cache = GenServerDbg.call(name(chain), :cache, @default_timeout)

    cache_results =
      Enum.map(slots, fn slot ->
        # batch_call skips rpc/3, so normalize here (QUANTITY must have no leading zeros)
        {:rpc, "eth_getStorageAt",
         normalize_args(chain, "eth_getStorageAt", [address, slot, block])}
      end)
      |> Enum.map(fn rpc = {:rpc, method, params} ->
        with %{"result" => result} <- Cache.get(cache, cache_key(chain, method, params)) do
          {rpc, result}
        else
          _ -> {rpc, nil}
        end
      end)

    calls =
      Enum.filter(cache_results, fn
        {_, nil} -> true
        _ -> false
      end)
      |> Enum.map(fn {rpc, _} -> rpc end)

    call_results =
      RemoteChain.Util.batch_call(name(chain), calls, @default_timeout)
      |> Enum.map(fn
        {:reply, %{"result" => result}} ->
          result

        {:reply, %{"error" => error}} ->
          raise "RPC error in get_storage_many(#{inspect({chain, address, slots, block})}): #{inspect(error)}"

        {:error, reason} ->
          raise "Batch error in get_storage_many(#{inspect({chain, address, slots, block})}): #{inspect(reason)}"

        :timeout ->
          raise "Timeout error in get_storage_many(#{inspect({chain, address, slots, block})})"
      end)

    Enum.zip(calls, call_results)
    |> Enum.reduce(cache_results, fn {rpc, result}, cache_results ->
      List.keyreplace(cache_results, rpc, 0, {rpc, result})
    end)
    |> Enum.map(fn {_, result} -> result end)
  end

  def call_cache(chain, to, from, data, block \\ "latest") do
    block = resolve_block(chain, block)
    rpc(chain, "eth_call", [%{to: to, data: data, from: from}, block])
  end

  def call(chain, to, from, data, block \\ "latest") do
    rpc!(chain, "eth_call", [%{to: to, data: data, from: from}, block])
  end

  def get_code(chain, address, block \\ "latest") do
    chain = normalize_chain(chain)
    cache = GenServerDbg.call(name(chain), :cache, @default_timeout)

    # Optimization since code once set can never change
    case Cache.get(cache, {chain, {:code, address}}) do
      nil ->
        code = rpc!(chain, "eth_getCode", [address, block])

        if Base16.decode(code) != "" do
          Cache.put(cache, {chain, {:code, address}}, code)
        end

        code

      code ->
        code
    end
  end

  def get_transaction_count(chain, address, block \\ "latest"),
    do: rpc!(chain, "eth_getTransactionCount", [address, block])

  def get_balance(chain, address, block \\ "latest"),
    do: rpc!(chain, "eth_getBalance", [address, block])

  # Also used by get_storage_many before batch_call (which skips rpc/3).
  @doc false
  def normalize_args(chain, "eth_getBalance", [address, block]) do
    [address, normalize_block(chain, block)]
  end

  def normalize_args(chain, "eth_getTransactionCount", [address, block]) do
    [address, normalize_block(chain, block)]
  end

  def normalize_args(chain, "eth_getBlockByNumber", [block, with_transactions]) do
    [normalize_block(chain, block), with_transactions]
  end

  def normalize_args(chain, "eth_call", [opts, block]) do
    [opts, normalize_block(chain, block)]
  end

  def normalize_args(chain, "eth_getCode", [address, block]) do
    [address, normalize_block(chain, block)]
  end

  def normalize_args(chain, "eth_getStorageAt", [address, slot, block]) do
    [address, slot, normalize_block(chain, block)]
  end

  def normalize_args(_chain, _method, args) do
    args
  end

  # JSON-RPC QUANTITY: no leading zeros. Padded "0x02f1cf00" is rejected as -32602 on Base.
  defp normalize_block(chain, block) do
    Base16.encode(resolve_block(chain, block), short: true)
  end

  @call_permit_address "0x000000000000000000000000000000000000080a"
  def get_last_change(chain, address, block \\ "latest") do
    chain = normalize_chain(chain)
    block = resolve_block(chain, block)

    cond do
      String.downcase(address) == @call_permit_address -> block
      diode?(chain) -> get_last_change_diode(chain, address, block)
      true -> get_last_change_other(chain, address, block)
    end
  end

  defp get_last_change_diode(chain, address, block) do
    cache = GenServerDbg.call(name(chain), :cache, @default_timeout)

    case Cache.get(cache, {chain, {:last_change_block, block}}) do
      nil ->
        root =
          get_account_root(chain, address, block)

        case Cache.get(cache, {chain, {:last_change_root, root}}) do
          nil ->
            GenServer.cast(name(chain), {:set_cache, {:last_change_root, root}, block})
            GenServer.cast(name(chain), {:set_cache, {:last_change_block, block}, block})
            block

          block ->
            GenServer.cast(name(chain), {:set_cache, {:last_change_block, block}, block})

            block
        end

      block ->
        block
    end
  end

  @doc false
  def last_change_window(chain, block) do
    interval = max(chain.expected_block_intervall(), 1)
    blocks_per_hour = div(3600, interval)
    bucket = max(div(12, interval), 2)
    {div(block, bucket) * bucket, blocks_per_hour}
  end

  defp get_last_change_other(chain, address, block) do
    {block, blocks_per_hour} = last_change_window(chain, block)

    # `ChangeTracker.sol` slot for signaling: 0x1e4717b2dc5dfd7f487f2043bfe9999372d693bf4d9c51b5b84f1377939cd487
    rpc!(chain, "eth_getStorageAt", [
      address,
      "0x1e4717b2dc5dfd7f487f2043bfe9999372d693bf4d9c51b5b84f1377939cd487",
      block
    ])
    |> Base16.decode_int()
    |> case do
      0 -> block - rem(block, blocks_per_hour)
      num -> max(min(num, block), block - rem(block, blocks_per_hour))
    end
  end

  def get_account_root(chain, address, block \\ "latest")

  def get_account_root(chain, address, block)
      when chain in [Chains.Diode, Chains.DiodeDev, Chains.DiodeStaging] do
    block = resolve_block(chain, block)
    msg = Rlp.encode!(["getaccount", block, Base16.decode(address)]) |> Base16.encode()

    rpc!(chain, "dio_edgev2", [msg])
    |> Base16.decode()
    |> Rlp.decode!()
    |> case do
      ["response", ret, _proofs] ->
        storage_root = ret |> Rlpx.list2map() |> Map.get("storage_root")

        if storage_root do
          Base16.encode(storage_root)
        else
          throw("No storage_root in account")
        end

      ["error", "account does not exist"] ->
        "0x"
    end
  end

  def get_account_root(chain, address, block) do
    if Base16.decode(get_code(chain, address, block)) == "" do
      "0x"
    else
      block = resolve_block(chain, block)
      # this code is specific to Moonbeam (EVM on Substrate) simulating the account_root
      # we're now using the `ChangeTracker.sol` slot for signaling: 0x1e4717b2dc5dfd7f487f2043bfe9999372d693bf4d9c51b5b84f1377939cd487

      last_change = get_last_change(chain, address, block)

      Hash.keccak_256(address <> "#{last_change}")
      |> Base16.encode()
    end
  end

  def rpc!(chain, method, params) do
    case rpc(chain, method, params) do
      %{"result" => ret} ->
        ret

      other ->
        raise "RPC error in #{inspect(chain)}.#{method}(#{inspect(params)}): #{inspect(other)}"
    end
  end

  def rpc(chain, method, params) do
    chain = normalize_chain(chain)
    params = normalize_args(chain, method, params)
    cache = GenServerDbg.call(name(chain), :cache, @default_timeout)
    result = Cache.get(cache, cache_key(chain, method, params))

    result =
      if diode?(chain) and method == "eth_getBlockByNumber" and
           result != nil and result["result"]["minerSignature"] == nil do
        # GenServer.cast(name(chain), {:refresh, method, params})
        nil
      else
        result
      end

    case result do
      nil ->
        rpc_direct(cache, chain, method, params)

      result ->
        if should_refresh_cached?(chain, method, params, result) and :rand.uniform() < 0.1 do
          schedule_refresh(chain, method, params)
        end

        result
    end
    |> maybe_validate_parent_block_cache(method, chain)
  end

  defp rpc_direct(cache, chain, method, params) do
    Cache.get(cache, cache_key(chain, method, params)) ||
      LocalLock.run({:rpc_direct, chain, method, params}, fn ->
        Cache.get(cache, cache_key(chain, method, params)) ||
          node_proxy_rpc(cache, chain, method, params)
      end)
  end

  defp node_proxy_rpc(cache, chain, method, params) do
    ret =
      GenServerDbg.call(NodeProxy.name(chain), {:rpc, method, params}, @default_timeout)
      |> case do
        {:error, :disconnect} ->
          Logger.warning(
            "RPC disconnect in #{inspect(chain)}.#{method}(#{inspect(params)}) retrying..."
          )

          GenServerDbg.call(NodeProxy.name(chain), {:rpc, method, params}, @default_timeout)

        other ->
          other
      end

    if should_cache_method(method, params) and should_cache_result(ret) do
      cache = Cache.put(cache, cache_key(chain, method, params), ret)
      maybe_invalidate_mismatched_parent(cache, chain, method, ret)
    end

    ret
  end

  defp cache_peek(%CacheChain{} = cache, key), do: CacheChain.peek(cache, key)
  defp cache_peek(cache, key), do: Cache.get(cache, key)

  defp cache_put_hot(%CacheChain{} = cache, key, value),
    do: CacheChain.put_async_invalidate(cache, key, value)

  defp cache_put_hot(cache, key, value), do: Cache.put(cache, key, value)

  @doc false
  def invalidate_mismatched_parent(cache, chain, block_number, parent_hash, opts \\ [])

  def invalidate_mismatched_parent(cache, chain, block_number, parent_hash, opts)
      when is_integer(block_number) and block_number > 1 and is_binary(parent_hash) do
    chain = normalize_chain(chain)
    parent_block_number = block_number - 1
    method = "eth_getBlockByNumber"
    async_backing? = Keyword.get(opts, :async_backing, false)

    Enum.reduce([false, true], cache, fn with_tx, acc ->
      params = normalize_args(chain, method, [parent_block_number, with_tx])
      key = cache_key(chain, method, params)

      case acc do
        %CacheChain{} = cc when async_backing? ->
          case RemoteChain.Cache.get(cc.a, key) do
            %{"result" => %{"hash" => block_hash}} when block_hash != parent_hash ->
              Logger.warning(
                "Parent block cache mismatch for block #{parent_block_number} (with_tx=#{with_tx}): #{parent_hash} != #{block_hash}"
              )

              %CacheChain{cc | a: RemoteChain.Cache.delete(cc.a, key)}
              |> tap(fn _ ->
                CacheChain.Invalidator.enqueue({:mismatch, key}, fn ->
                  delete_mismatched_backing(cc, key, parent_hash, parent_block_number, with_tx)
                end)
              end)

            nil ->
              CacheChain.Invalidator.enqueue({:mismatch, key}, fn ->
                delete_mismatched_backing(cc, key, parent_hash, parent_block_number, with_tx)
              end)

              cc

            _ ->
              cc
          end

        _ ->
          case cache_peek(acc, key) do
            %{"result" => %{"hash" => block_hash}} when block_hash != parent_hash ->
              Logger.warning(
                "Parent block cache mismatch for block #{parent_block_number} (with_tx=#{with_tx}): #{parent_hash} != #{block_hash}"
              )

              Cache.delete(acc, key)

            _ ->
              acc
          end
      end
    end)
  end

  def invalidate_mismatched_parent(cache, _chain, _block_number, _parent_hash, _opts), do: cache

  defp delete_mismatched_backing(
         %CacheChain{} = cc,
         key,
         parent_hash,
         parent_block_number,
         with_tx
       ) do
    try do
      LocalLock.run({CacheChain, key}, fn ->
        case RemoteChain.Cache.get(cc.a, key) do
          %{"result" => %{"hash" => block_hash}} when block_hash != parent_hash ->
            Logger.warning(
              "Parent block cache mismatch for block #{parent_block_number} (with_tx=#{with_tx}): #{parent_hash} != #{block_hash}"
            )

            RemoteChain.Cache.delete(cc.a, key)

          _ ->
            :ok
        end

        case RemoteChain.Cache.get(cc.b, key) do
          %{"result" => %{"hash" => block_hash}} when block_hash != parent_hash ->
            Logger.warning(
              "Parent block cache mismatch in backing tier for block #{parent_block_number} (with_tx=#{with_tx}): #{parent_hash} != #{block_hash}"
            )

            RemoteChain.Cache.delete(cc.b, key)

          _ ->
            :ok
        end
      end)
    rescue
      ArgumentError -> :ok
    catch
      :exit, {:noproc, _} -> :ok
      :exit, {:normal, _} -> :ok
      :exit, {:shutdown, _} -> :ok
      :exit, {{:shutdown, _}, _} -> :ok
    end
  end

  defp maybe_invalidate_mismatched_parent(cache, chain, method, ret, opts \\ [])

  defp maybe_invalidate_mismatched_parent(
         cache,
         chain,
         "eth_getBlockByNumber",
         %{"result" => %{"parentHash" => parent_hash, "number" => block_number}},
         opts
       )
       when is_binary(parent_hash) and is_binary(block_number) do
    case parse_pinned_block(block_number) do
      num when is_integer(num) and num > 1 ->
        invalidate_mismatched_parent(cache, chain, num, parent_hash, opts)

      _ ->
        cache
    end
  end

  defp maybe_invalidate_mismatched_parent(cache, _chain, _method, _ret, _opts), do: cache

  def maybe_validate_parent_block_cache(
        ret = %{"result" => %{"parentHash" => parent_hash, "number" => block_number}},
        "eth_getBlockByNumber",
        chain
      )
      when is_binary(parent_hash) and is_binary(block_number) do
    case parse_pinned_block(block_number) do
      num when is_integer(num) and num > 1 ->
        parent_block_number = num - 1

        Debouncer.immediate2(
          {__MODULE__, :validate_parent_block_cache, parent_block_number, parent_hash, chain},
          fn ->
            validate_parent_block_cache(parent_block_number, parent_hash, chain)
          end,
          :timer.minutes(5)
        )

      _ ->
        :ok
    end

    ret
  end

  def maybe_validate_parent_block_cache(other, _method, _chain), do: other

  def validate_parent_block_cache(parent_block_number, _parent_hash, _chain)
      when parent_block_number <= 0,
      do: :ok

  def validate_parent_block_cache(parent_block_number, parent_hash, chain) do
    chain = normalize_chain(chain)
    cache = GenServerDbg.call(name(chain), :cache, @default_timeout)
    invalidate_mismatched_parent(cache, chain, parent_block_number + 1, parent_hash)
  end

  @impl true
  def handle_call(
        :block_number,
        from,
        state = %RPCCache{block_number: nil, block_number_requests: requests}
      ) do
    {:noreply, %RPCCache{state | block_number_requests: [from | requests]}}
  end

  def handle_call(:block_number, _from, state = %RPCCache{block_number: number}) do
    {:reply, number, state}
  end

  def handle_call(:cache, _from, state = %RPCCache{cache: cache}) do
    {:reply, cache, state}
  end

  def handle_call({:rpc, method, params}, from, state = %RPCCache{}) do
    {:noreply, send_request(method, params, from, state)}
  end

  @impl true
  def handle_cast({:refresh, method, params}, state = %RPCCache{}) do
    {:noreply, send_request(method, params, nil, state)}
  end

  def handle_cast(:reset_block_number, state = %RPCCache{chain: chain}) do
    erase_cached_block_number(chain)
    # Leave block_number_requests as is - they will get the new block when NodeProxy sends it
    {:noreply, %RPCCache{state | block_number: nil}}
  end

  def handle_cast({:set_cache, key, value}, state = %RPCCache{chain: chain, cache: cache}) do
    cache = Cache.put(cache, {normalize_chain(chain), key}, value)
    {:noreply, %RPCCache{state | cache: cache}}
  end

  defp send_request(method, params, from, state = %RPCCache{request_rpc: request_rpc}) do
    now = System.os_time(:millisecond)

    case Map.get(request_rpc, {method, params}) do
      nil ->
        new_request(method, params, from, state)

      {time, _set} when now - time > @default_timeout ->
        new_request(method, params, from, state)

      {time, set} ->
        request_rpc = Map.put(request_rpc, {method, params}, {time, MapSet.put(set, from)})
        %RPCCache{state | request_rpc: request_rpc}
    end
  end

  defp new_request(
         method,
         params,
         from,
         state = %RPCCache{chain: chain, request_rpc: request_rpc, request_collection: col}
       ) do
    col =
      :gen_server.send_request(
        NodeProxy.name(chain),
        {:rpc, method, params},
        {method, params},
        col
      )

    now = System.os_time(:millisecond)
    request_rpc = Map.put(request_rpc, {method, params}, {now, MapSet.new([from])})
    %RPCCache{state | request_rpc: request_rpc, request_collection: col}
  end

  @impl true
  def handle_info(
        {{NodeProxy, _chain}, :block_number, block_number, header},
        state = %RPCCache{block_number_requests: requests, chain: chain, cache: cache}
      ) do
    for from <- requests do
      GenServer.reply(from, block_number)
    end

    cache = inject_block_header(cache, chain, block_number, header)
    set_cached_block_number(chain, block_number)

    # for development nodes we need to ensure block_number > 0 (genesis)
    # to prevent block-reorgs from causing issues we're doing 5 blocks delay
    if optimistic_caching?() and block_number > 5 do
      optimistic_block = block_number - 5

      if should_spawn_optimistic_cache?(cache, chain, optimistic_block) do
        spawn(__MODULE__, :optimistic_block_cache, [optimistic_block, chain])
      end
    end

    {:noreply,
     %RPCCache{state | cache: cache, block_number: block_number, block_number_requests: []}}
  end

  def handle_info(
        msg,
        state = %RPCCache{
          cache: cache,
          chain: chain,
          request_collection: col,
          request_rpc: request_rpc
        }
      ) do
    case :gen_server.check_response(msg, col, true) do
      :no_request ->
        Logger.info("#{__MODULE__}(#{chain}) received no_request: #{inspect(msg)}")
        {:noreply, state}

      :no_reply ->
        Logger.info("#{__MODULE__}(#{chain}) received no_reply: #{inspect(msg)}")
        {:noreply, state}

      {ret, {method, params}, col} ->
        {state, ret} =
          case ret do
            {:reply, ret} ->
              state =
                if should_cache_method(method, params) and should_cache_result(ret) do
                  cache = cache_put_hot(cache, cache_key(chain, method, params), ret)

                  cache =
                    maybe_invalidate_mismatched_parent(cache, chain, method, ret,
                      async_backing: true
                    )

                  %RPCCache{state | cache: cache}
                else
                  Logger.info(
                    "Not caching rpc request result #{inspect(ret)} from: #{inspect({method, params})}"
                  )

                  state
                end

              {state, ret}

            {:error, _reason} ->
              {state, ret}
          end

        {{_time, froms}, request_rpc} = Map.pop(request_rpc, {method, params}, {nil, []})

        for from <- froms do
          if from != nil, do: GenServer.reply(from, ret)
        end

        state = %RPCCache{state | request_collection: col, request_rpc: request_rpc}
        {:noreply, state}
    end
  end

  @header_fields ~w(hash nonce miner number parentHash stateRoot timestamp transactionsRoot)

  @doc """
  Primes the `eth_getBlockByNumber(block, false)` cache entry from the block
  header received via the `newHeads` subscription.

  Providers announce new blocks via the subscription slightly before they are
  able to serve them over `eth_getBlockByNumber`, so fetching the just
  announced block can return a `nil` result for a short window. By injecting
  the subscription header into the cache before `NodeProxy` notifies its
  subscribers, those fetches become cache hits and never observe the gap.

  Headers that are missing any required field (or whose `number` does not
  match the announced block) are skipped, leaving the regular fetch path in
  place. `nil` headers are sent for number-only announcements.

  `Chains.OasisSapphire` is skipped because its `newHeads` subscription returns
  an Ethereum RLP header hash instead of the Oasis runtime block hash returned
  by `eth_getBlockByNumber` (and verified by Sapphire signed simulate calls).

  Returns the (possibly updated) cache.
  """
  def inject_block_header(cache, _chain, _block_number, nil), do: cache

  # Oasis Sapphire's `newHeads` subscription returns an Ethereum RLP header
  # hash rather than the Oasis runtime block hash returned by
  # `eth_getBlockByNumber` (and checked by Sapphire signed simulate calls).
  # Priming the `eth_getBlockByNumber` cache from `newHeads` poisons every
  # announced block and causes `unexpected base block` errors.
  def inject_block_header(cache, Chains.OasisSapphire, _block_number, _header), do: cache

  def inject_block_header(cache, chain, block_number, header)
      when is_map(header) do
    fields = if diode?(chain), do: ["minerSignature" | @header_fields], else: @header_fields

    valid? =
      Enum.all?(fields, fn field ->
        match?("0x" <> _, header[field])
      end) and parse_pinned_block(header["number"]) == block_number

    if valid? do
      block =
        header
        |> Map.put_new("transactions", [])
        |> Map.put_new("uncles", [])

      cache =
        cache_put_hot(
          cache,
          cache_key(chain, "eth_getBlockByNumber", [normalize_block(chain, block_number), false]),
          %{"result" => block}
        )

      invalidate_mismatched_parent(cache, chain, block_number, header["parentHash"],
        async_backing: true
      )
    else
      cache
    end
  end

  def inject_block_header(cache, _chain, _block_number, _header), do: cache

  @doc false
  def should_spawn_optimistic_cache?(cache, chain, block_number) do
    chain = normalize_chain(chain)

    if diode?(chain) do
      true
    else
      key =
        cache_key(chain, "eth_getBlockByNumber", [normalize_block(chain, block_number), false])

      Cache.get(cache, key) == nil
    end
  end

  def optimistic_block_cache(block_number, chain) do
    chain = normalize_chain(chain)

    if diode?(chain) do
      rpc(chain, "dio_edgev2", [Base16.encode(Rlp.encode!(["getblockheader2", block_number]))])
      get_block_by_number(chain, block_number)
    else
      cache = GenServerDbg.call(name(chain), :cache, @default_timeout)
      params = normalize_args(chain, "eth_getBlockByNumber", [block_number, false])

      if Cache.get(cache, cache_key(chain, "eth_getBlockByNumber", params)) == nil do
        rpc_direct(cache, chain, "eth_getBlockByNumber", params)
      else
        :ok
      end
    end
  end

  def resolve_block(chain, tag) when tag in ["latest", "pending", "safe", "finalized"],
    do: block_number(chain)

  def resolve_block(_chain, "earliest"), do: 0
  def resolve_block(_chain, block) when is_integer(block), do: block
  def resolve_block(_chain, "0x" <> _ = block), do: Base16.decode_int(block)
  def resolve_block(_chain, _invalid), do: throw(:bad_request)

  defp name(nil), do: raise("Chain `nil` not found")

  defp name(chain) do
    impl = RemoteChain.chainimpl(chain)
    {:global, {__MODULE__, impl}}
  end

  defp should_cache_method("dio_edgev2", [hex]) do
    case hd(Rlp.decode!(Base16.decode(hex))) do
      "ticket" -> false
      _other -> true
    end
  end

  defp should_cache_method(_method, _args) do
    # IO.inspect({method, params}, label: "should_cache_method")
    true
  end

  defp should_cache_result(%{"result" => ret}), do: ret != nil
  defp should_cache_result(_ret), do: false

  defp diode?(chain) do
    chain in [Chains.Diode, Chains.DiodeDev, Chains.DiodeStaging]
  end
end
