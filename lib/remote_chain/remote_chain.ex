# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule RemoteChain do
  @moduledoc """
  Wrapper to access RemoteChain details. Usually each method requires the chain_id to be passed as the first argument.
  """

  alias DiodeClient.Base16

  def epoch(chain_id, number \\ nil)

  def epoch(chain_id, nil) do
    case final_epoch(chain_id) do
      final when is_integer(final) -> final
      nil -> chainimpl(chain_id).epoch(peaknumber(chain_id))
    end
  end

  def epoch(chain_id, number), do: chainimpl(chain_id).epoch(number)

  @doc """
  Valid ticket epochs for `chain_id`.

  Active chains accept `[current, current - 1]` from the chain's peak block.
  Frozen chains (such as retired Moonbeam) stop advancing their peak block,
  so legacy clients may submit either the chain's final epoch (`v1.18.10`) or
  the current wall-clock epoch (`<= v1.18.6`).
  """
  def recent_ticket_epochs(chain_id) do
    recent_ticket_epochs(chain_id, epoch(chain_id), System.os_time(:second))
  end

  def recent_ticket_epochs(chain_id, chain_epoch, now_seconds)
      when is_integer(chain_epoch) and is_integer(now_seconds) do
    if frozen?(chain_id) do
      wall_epoch = div(now_seconds, chainimpl(chain_id).epoch_duration())
      Enum.uniq([wall_epoch, wall_epoch - 1, chain_epoch, chain_epoch - 1])
    else
      [chain_epoch, chain_epoch - 1]
    end
  end

  def epoch_progress(chain_id, number), do: chainimpl(chain_id).epoch_progress(number)

  def block(chain_id, number),
    do:
      RemoteChain.RPCCache.get_block_by_number(chain_id, number) ||
        raise("Failed to get block #{number} for chain #{chain_id}. Check the RPC endpoint.")

  def blockhash(chain_id, number), do: block(chain_id, number)["hash"] |> Base16.decode()
  def blocktime(chain_id, number), do: block(chain_id, number)["timestamp"] |> Base16.decode_int()

  def peaknumber(chain_id) do
    case final_block_number(chain_id) do
      final when is_integer(final) -> final
      nil -> RemoteChain.RPCCache.block_number(chain_id)
    end
  end

  def registry_address(chain_id), do: chainimpl(chain_id).registry_address()
  def developer_fleet_address(chain_id), do: chainimpl(chain_id).developer_fleet_address()
  def transaction_hash(chain_id), do: chainimpl(chain_id).transaction_hash()

  if Mix.env() == :test do
    def diode_l1_fallback(), do: Chains.Anvil
    @chains [Chains.Anvil]
  else
    def diode_l1_fallback(), do: Chains.Diode

    @chains [
      Chains.Diode,
      Chains.OasisSapphire,
      Chains.Base
    ]
  end

  @all_chains Enum.uniq([
                Chains.Diode,
                Chains.DiodeDev,
                Chains.DiodeStaging,
                Chains.Moonbeam,
                Chains.OasisSapphire,
                Chains.Base | @chains
              ])

  @doc """
  This function reads endpoints from environment variables when available. So it's possible
  to override the default endpoints by setting the environment variables like `CHAINS_MOONBEAM_WS`.
  """
  def ws_endpoints(chain) do
    String.upcase("#{inspect(chain)}_WS")
    |> String.replace(".", "_")
    |> maybe_override(chain, :ws_endpoints)
  end

  def ws_fallback_endpoints(chain) do
    String.upcase("#{inspect(chain)}_WS_FALLBACK")
    |> String.replace(".", "_")
    |> System.get_env()
    |> case do
      nil -> []
      value -> String.split(value)
    end
  end

  @doc """
  This function reads endpoints from environment variables when available. So it's possible
  to override the default endpoints by setting the environment variables like `CHAINS_MOONBEAM_RPC`.
  """
  def rpc_endpoints(chain) do
    String.upcase("#{inspect(chain)}_RPC")
    |> String.replace(".", "_")
    |> maybe_override(chain, :rpc_endpoints)
  end

  defp maybe_override(name, chain, key) do
    case System.get_env(name) do
      nil -> List.wrap(apply(chainimpl(chain), key, []))
      "!" <> value -> String.split(value)
      "+" <> value -> String.split(value) ++ List.wrap(apply(chainimpl(chain), key, []))
      value -> String.split(value)
    end
  end

  def chains(), do: @chains

  @doc """
  Chains routed on Edge v2 prefixes. Includes retired frozen chains with static
  final headers (such as Moonbeam) so legacy clients keep getting answers
  without spawning a `RemoteChain.Sup` or issuing Moonbeam RPCs.
  """
  def edge_chains(), do: Enum.uniq(@chains ++ [Chains.Moonbeam])

  @doc """
  Whether the node should attempt to submit transactions to this chain.

  Moonbeam no longer accepts new transactions; treat submits as immediate
  reverts instead of forwarding them to the network.
  """
  def accepts_transactions?(chain) do
    chainimpl(chain) != Chains.Moonbeam
  end

  @doc """
  Whether the chain has stopped producing blocks permanently.

  Opt-in per chain via `Chain.frozen?/0`; defaults to `false` for chains
  that do not declare the function. Used to disable the WSConn staleness
  watchdog and the endpoint freshness check, both of which would otherwise
  reject healthy connections to a chain whose head is fixed.
  """
  def frozen?(chain) do
    impl = chainimpl(chain)
    Code.ensure_loaded?(impl) and function_exported?(impl, :frozen?, 0) and impl.frozen?()
  end

  @doc """
  The final block number of a frozen chain, or `nil` for chains that are
  still producing blocks (or have not declared `Chain.final_block_number/0`).
  """
  def final_block_number(chain) do
    impl = chainimpl(chain)

    cond do
      not Code.ensure_loaded?(impl) -> nil
      not function_exported?(impl, :final_block_number, 0) -> nil
      true -> impl.final_block_number()
    end
  end

  @doc """
  The epoch corresponding to a frozen chain's final block, or `nil` for active chains.
  """
  def final_epoch(chain) do
    impl = chainimpl(chain)

    cond do
      not Code.ensure_loaded?(impl) -> nil
      not function_exported?(impl, :final_epoch, 0) -> nil
      true -> impl.final_epoch()
    end
  end

  @doc """
  The static final block header map for a frozen chain, or `nil` for active chains.
  """
  def final_block_header(chain) do
    impl = chainimpl(chain)

    cond do
      not Code.ensure_loaded?(impl) -> nil
      not function_exported?(impl, :final_block_header, 0) -> nil
      true -> impl.final_block_header()
    end
  end

  @doc false
  def execution_reverted_rpc_error do
    %{"code" => -32000, "message" => "execution reverted"}
  end

  for chain <- @all_chains do
    def chainimpl(unquote(chain.chain_id())), do: unquote(chain)
    def chainimpl(unquote(chain.chain_prefix())), do: unquote(chain)
    def chainimpl(unquote(chain)), do: unquote(chain)
  end

  def chainimpl(module) when is_atom(module), do: module
  def chainimpl(other), do: raise("Unknown chain #{inspect(other)}")
end
