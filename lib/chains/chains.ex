# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Chains do
  @epoch_block_cache :chains_epoch_block_cache

  def epoch(chain, block_height) do
    div(RemoteChain.blocktime(chain, block_height), chain.epoch_duration())
  end

  def epoch_progress(chain, block_height) do
    rem(RemoteChain.blocktime(chain, block_height), chain.epoch_duration()) /
      chain.epoch_duration()
  end

  @doc """
  Returns the first block whose timestamp is at or after `epoch * epoch_duration()`.

  Uses binary search over real block timestamps instead of extrapolating from a
  fixed block interval. Moonbeam's RT3000 upgrade (block 7_299_818) halved block
  time from 12s to 6s; a single-interval estimate drifts by weeks for older epochs.
  """
  def epoch_block(chain, epoch) when is_atom(chain) do
    ensure_epoch_block_cache()

    DiodeClient.ETSLru.fetch(@epoch_block_cache, {chain, epoch}, fn ->
      epoch_block_uncached(chain, epoch)
    end)
  end

  @doc false
  def first_block_at_or_after_timestamp(blocktime_fun, target, lo, hi)
      when is_function(blocktime_fun, 1) and is_integer(target) and lo <= hi do
    first_block_at_or_after_timestamp_loop(blocktime_fun, target, lo, hi)
  end

  defp first_block_at_or_after_timestamp_loop(blocktime_fun, target, lo, hi) when lo < hi do
    mid = div(lo + hi, 2)

    case safe_blocktime(blocktime_fun, mid) do
      {:ok, ts} when ts < target ->
        first_block_at_or_after_timestamp_loop(blocktime_fun, target, mid + 1, hi)

      {:ok, _ts} ->
        first_block_at_or_after_timestamp_loop(blocktime_fun, target, lo, mid)

      {:pruned, {:earliest, min_block}} ->
        next_lo = min(max(mid + 1, min_block), hi)
        first_block_at_or_after_timestamp_loop(blocktime_fun, target, next_lo, hi)

      {:pruned, :unknown} ->
        first_block_at_or_after_timestamp_loop(blocktime_fun, target, mid + 1, hi)
    end
  end

  defp first_block_at_or_after_timestamp_loop(_blocktime_fun, _target, lo, _hi), do: lo

  @doc false
  def epoch_block_with_hint(blocktime_fun, target, peak, peak_ts, expected_interval)
      when is_function(blocktime_fun, 1) and is_integer(target) and is_integer(peak) and
             is_integer(peak_ts) and is_number(expected_interval) and expected_interval > 0 do
    if target > peak_ts do
      peak
    else
      est =
        timestamp_block(peak, peak_ts, target, expected_interval)
        |> max(1)
        |> min(peak)

      {lo, hi} = bracket_timestamp(blocktime_fun, target, est, peak)
      first_block_at_or_after_timestamp(blocktime_fun, target, lo, hi)
    end
  end

  defp bracket_timestamp(blocktime_fun, target, est, peak) do
    case safe_blocktime(blocktime_fun, est) do
      {:ok, ts} when ts < target ->
        expand_hi(blocktime_fun, target, est, min(peak, est + 1024), peak, 2048)

      {:ok, _ts} ->
        expand_lo(blocktime_fun, target, max(1, est - 1024), est, 2048)

      {:pruned, {:earliest, min_block}} ->
        lo = min_block |> max(1) |> min(peak)
        {lo, peak}

      {:pruned, :unknown} ->
        {min(est + 1, peak), peak}
    end
  end

  defp expand_hi(_blocktime_fun, _target, lo, hi, peak, _step) when hi >= peak, do: {lo, peak}

  defp expand_hi(blocktime_fun, target, lo, hi, peak, step) do
    case safe_blocktime(blocktime_fun, hi) do
      {:ok, ts} when ts < target ->
        expand_hi(blocktime_fun, target, hi, min(peak, hi + step), peak, step * 2)

      {:ok, _ts} ->
        {lo, hi}

      {:pruned, {:earliest, min_block}} ->
        {min(max(lo, min_block), peak), peak}

      {:pruned, :unknown} ->
        {lo, peak}
    end
  end

  defp expand_lo(_blocktime_fun, _target, lo, hi, _step) when lo <= 1, do: {1, hi}

  defp expand_lo(blocktime_fun, target, lo, hi, step) do
    case safe_blocktime(blocktime_fun, lo) do
      {:ok, ts} when ts >= target ->
        expand_lo(blocktime_fun, target, max(1, lo - step), lo, step * 2)

      {:ok, _ts} ->
        {lo, hi}

      {:pruned, {:earliest, min_block}} ->
        {max(1, min(min_block, hi)), hi}

      {:pruned, :unknown} ->
        {lo, hi}
    end
  end

  defp safe_blocktime(blocktime_fun, block) do
    {:ok, blocktime_fun.(block)}
  rescue
    e ->
      msg = Exception.message(e)

      if String.contains?(msg, "pruned history") or String.contains?(msg, "earliest available") do
        case Regex.run(~r/earliest available (\d+)/, msg) do
          [_, digits] -> {:pruned, {:earliest, String.to_integer(digits)}}
          _ -> {:pruned, :unknown}
        end
      else
        reraise e, __STACKTRACE__
      end
  end

  defp epoch_block_uncached(chain, epoch) do
    target = epoch * chain.epoch_duration()
    peak = RemoteChain.peaknumber(chain)
    peak_ts = RemoteChain.blocktime(chain, peak)

    epoch_block_with_hint(
      fn n -> RemoteChain.blocktime(chain, n) end,
      target,
      peak,
      peak_ts,
      chain.expected_block_intervall()
    )
  end

  @doc """
  Child spec for the supervised `:chains_epoch_block_cache` ETS LRU table so
  cached epoch block lookups persist across ephemeral request processes.
  """
  def epoch_block_cache_spec do
    %{
      id: @epoch_block_cache,
      start: {DiodeClient.ETSLru, :start_link, [@epoch_block_cache, 512]}
    }
  end

  defp ensure_epoch_block_cache() do
    if :ets.info(@epoch_block_cache) == :undefined do
      try do
        DiodeClient.ETSLru.new(@epoch_block_cache, 512)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  # Approximate inverse of epoch/1; kept for reference and tests.
  def timestamp_block(base_height, base_timestamp, search_timestamp, block_intervall) do
    base_height - floor((base_timestamp - search_timestamp) / block_intervall)
  end

  if Mix.env() == :test do
    def default_ticket_chain(), do: Chains.Anvil
  else
    def default_ticket_chain(), do: Chains.Base
  end
end

defmodule Chains.Diode do
  alias DiodeClient.{Base16, Hash}

  def chain_id(), do: 15
  def expected_block_intervall(), do: 15
  def epoch(n), do: div(n, 40320)
  def epoch_progress(n), do: rem(n, 40320) / 40320
  def epoch_block(epoch), do: epoch * 40320
  def chain_prefix(), do: "diode"
  def rpc_endpoints(), do: ["https://prenet.diode.io:8443"]
  def ws_endpoints(), do: ["wss://prenet.diode.io:8443/ws"]
  def registry_address(), do: Base16.decode("0x5000000000000000000000000000000000000000")
  def developer_fleet_address(), do: Base16.decode("0x6000000000000000000000000000000000000000")
  def transaction_hash(), do: &Hash.sha3_256/1
end

defmodule Chains.DiodeStaging do
  alias DiodeClient.{Base16, Hash}

  def chain_id(), do: 13
  def expected_block_intervall(), do: 15
  def epoch(n), do: div(n, 40320)
  def epoch_progress(n), do: rem(n, 40320) / 40320
  def epoch_block(epoch), do: epoch * 40320
  def chain_prefix(), do: "diodestg"
  def rpc_endpoints(), do: ["https://staging.diode.io:8443"]
  def ws_endpoints(), do: ["wss://staging.diode.io:8443/ws"]
  def registry_address(), do: Base16.decode("0x5000000000000000000000000000000000000000")
  def developer_fleet_address(), do: Base16.decode("0x6000000000000000000000000000000000000000")
  def transaction_hash(), do: &Hash.sha3_256/1
end

defmodule Chains.DiodeDev do
  alias DiodeClient.{Base16, Hash}

  def chain_id(), do: 5777
  def expected_block_intervall(), do: 15
  def epoch(n), do: div(n, 40320)
  def epoch_progress(n), do: rem(n, 40320) / 40320
  def epoch_block(epoch), do: epoch * 40320
  def chain_prefix(), do: "ddev"
  def rpc_endpoints(), do: ["http://localhost:8443"]
  def ws_endpoints(), do: ["ws://localhost:8443/ws"]
  def registry_address(), do: Base16.decode("0x5000000000000000000000000000000000000000")
  def developer_fleet_address(), do: Base16.decode("0x6000000000000000000000000000000000000000")
  def transaction_hash(), do: &Hash.sha3_256/1
end

defmodule Chains.Moonbeam do
  alias DiodeClient.{Base16, Hash}

  @doc """
  Last block Moonbeam produced before the chain halted. Treated as the
  permanent head by `RemoteChain` so the staleness watchdog does not keep
  evicting healthy connections to a chain that will never produce another
  block. Update this if/when the chain resumes or hard-forks.
  """
  @final_block_number 16_796_699
  @final_block_timestamp 1_786_361_772
  @final_epoch div(@final_block_timestamp, 2_592_000)

  def chain_id(), do: 1284
  def expected_block_intervall(), do: 6
  def epoch(@final_block_number), do: @final_epoch
  def epoch(n), do: Chains.epoch(__MODULE__, n)
  def epoch_progress(n), do: Chains.epoch_progress(__MODULE__, n)

  def epoch_block(epoch), do: Chains.epoch_block(__MODULE__, epoch)

  def epoch_duration(), do: 2_592_000
  def chain_prefix(), do: "glmr"

  @doc """
  Whether this chain has stopped producing blocks permanently. When true,
  the WSConn staleness watchdog is disabled (the chain will never satisfy
  it) and the provider's `latest` block must match `final_block_number/0`
  for endpoint health checks.
  """
  def frozen?, do: true

  @doc "The final block number of this chain. Only meaningful when `frozen?/0` is true."
  def final_block_number, do: @final_block_number

  @doc "The unix timestamp of `final_block_number/0`."
  def final_block_timestamp, do: @final_block_timestamp

  @doc "The ticket epoch corresponding to `final_block_number/0`."
  def final_epoch, do: @final_epoch

  @doc "Static final block header for serving legacy clients without Moonbeam RPC."
  def final_block_header do
    %{
      "block_hash" =>
        Base16.decode("0xb0f26105835bc47af66c29df7a60acd7abda9fb709cd051bc5e65ccec415fb6d"),
      "miner" => Base16.decode("0xe751b9ea560a200161d1b70249495e3d22ec5b00"),
      "miner_signature" => nil,
      "nonce" => 0,
      "number" => @final_block_number,
      "previous_block" =>
        Base16.decode("0xc991dac4a370ea4c26ee5b97cb88b4ca72459494b42cc1f862f474a7b62b2311"),
      "state_hash" =>
        Base16.decode("0x4a44d6929145d77460d15d4623d58116cf886a3f9c56f68349f2f53ce353d483"),
      "timestamp" => @final_block_timestamp,
      "transaction_hash" =>
        Base16.decode("0x56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421")
    }
  end

  def additional_endpoints() do
    ~w(
      https://moonbeam.api.onfinality.io/public
      https://moonbeam.unitedbloc.com
      https://1rpc.io/glmr)
  end

  def rpc_endpoints(), do: RemoteChain.ChainList.rpc_endpoints(__MODULE__, additional_endpoints())
  def ws_endpoints(), do: RemoteChain.ChainList.ws_endpoints(__MODULE__, additional_endpoints())
  def registry_address(), do: Base16.decode("0xD78653669fd3df4dF8F3141Ffa53462121d117a4")
  def developer_fleet_address(), do: Base16.decode("0x8aFe08d333f785C818199a5bdc7A52ac6Ffc492A")
  def transaction_hash(), do: &Hash.keccak_256/1

  def check_url(url) do
    # Smoke check for BNS contract check, only for debugging
    RemoteChain.HTTP.rpc(url, "eth_call", [
      %{to: "0x8A093E3A83F63A00FFFC4729AA55482845A49294", data: "0xbb62860d"},
      "latest"
    ])
    |> case do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end
end

defmodule Chains.Moonriver do
  alias DiodeClient.{Base16, Hash}

  def chain_id(), do: 1285
  def expected_block_intervall(), do: 6
  def epoch(n), do: Chains.epoch(__MODULE__, n)
  def epoch_progress(n), do: Chains.epoch_progress(__MODULE__, n)
  def epoch_block(epoch), do: Chains.epoch_block(__MODULE__, epoch)
  def epoch_duration(), do: 2_592_000
  def chain_prefix(), do: "movr"

  def additional_endpoints(),
    do:
      ~w(https://moonriver-rpc.dwellir.com https://moonriver.api.onfinality.io/public https://moonriver.unitedbloc.com https://moonriver.public.curie.radiumblock.co/http https://moonriver.rpc.grove.city/v1/01fdb492)

  def rpc_endpoints(), do: RemoteChain.ChainList.rpc_endpoints(__MODULE__, additional_endpoints())
  def ws_endpoints(), do: RemoteChain.ChainList.ws_endpoints(__MODULE__, additional_endpoints())
  def registry_address(), do: Base16.decode("0xEb0aDCd736Ae9341DFb635759C5D7D6c2D51B673")
  def developer_fleet_address(), do: Base16.decode("0x6000000000000000000000000000000000000000")
  def transaction_hash(), do: &Hash.keccak_256/1
end

defmodule Chains.OasisSapphire do
  alias DiodeClient.{Base16, Hash}

  def chain_id(), do: 23294
  def expected_block_intervall(), do: 6
  def epoch(n), do: Chains.epoch(__MODULE__, n)
  def epoch_progress(n), do: Chains.epoch_progress(__MODULE__, n)
  def epoch_block(epoch), do: Chains.epoch_block(__MODULE__, epoch)
  def epoch_duration(), do: 2_592_000
  def chain_prefix(), do: "sapphire"
  def rpc_endpoints(), do: RemoteChain.ChainList.rpc_endpoints(__MODULE__)
  def ws_endpoints(), do: RemoteChain.ChainList.ws_endpoints(__MODULE__)
  def registry_address(), do: raise("not implemented")
  def developer_fleet_address(), do: raise("not implemented")
  def transaction_hash(), do: &Hash.keccak_256/1
end

defmodule Chains.Base do
  alias DiodeClient.{Base16, Hash, Shell.Base}

  def chain_id(), do: Base.chain_id()
  def expected_block_intervall(), do: 2
  def epoch(n), do: Chains.epoch(__MODULE__, n)
  def epoch_progress(n), do: Chains.epoch_progress(__MODULE__, n)
  def epoch_block(epoch), do: Chains.epoch_block(__MODULE__, epoch)
  def epoch_duration(), do: 2_592_000
  def chain_prefix(), do: "base"

  def additional_endpoints() do
    ~w(
      wss://base-rpc.publicnode.com
      wss://base.gateway.tenderly.co
      wss://base.drpc.org
      wss://base-rpc.blockreq.com/v1/rpc/public
      https://mainnet.base.org
      https://base-rpc.publicnode.com
      https://base.drpc.org
      https://base.gateway.tenderly.co
      https://base-rpc.blockreq.com/v1/rpc/public
      https://base.public.blockpi.network/v1/rpc/public
    )
  end

  def rpc_endpoints(), do: RemoteChain.ChainList.rpc_endpoints(__MODULE__, additional_endpoints())
  def ws_endpoints(), do: RemoteChain.ChainList.ws_endpoints(__MODULE__, additional_endpoints())
  def registry_address(), do: Base16.decode("0xfbfAF5BfF947869490C05d949c1BA5e260D6bd6E")
  def developer_fleet_address(), do: Base16.decode("0x5c6ED819886b77017baAf81ef0E7abEAcb17bD1D")
  def transaction_hash(), do: &Hash.keccak_256/1
end
