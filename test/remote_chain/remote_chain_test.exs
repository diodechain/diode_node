# Diode Server
# Copyright 2021-2026 Diode
# Licensed under the Diode License, Version 1.1

defmodule RemoteChainTest do
  use ExUnit.Case, async: false

  describe "accepts_transactions?/1" do
    test "returns false for Moonbeam (module, chain id, and prefix)" do
      refute RemoteChain.accepts_transactions?(Chains.Moonbeam)
      refute RemoteChain.accepts_transactions?(Chains.Moonbeam.chain_id())
      refute RemoteChain.accepts_transactions?("glmr")
    end

    test "returns true for other configured chains" do
      assert RemoteChain.accepts_transactions?(Chains.Diode)
      assert RemoteChain.accepts_transactions?(Chains.OasisSapphire)
      assert RemoteChain.accepts_transactions?(Chains.Base)
    end
  end

  describe "ws_endpoints/1 env override" do
    @env_key "CHAINS_DIODE_WS"

    setup do
      prev = System.get_env(@env_key)

      on_exit(fn ->
        if prev, do: System.put_env(@env_key, prev), else: System.delete_env(@env_key)
      end)

      :ok
    end

    test "bang prefix replaces ChainImpl defaults" do
      System.put_env(@env_key, "!ws://local-override.example/ws")
      assert RemoteChain.ws_endpoints(Chains.Diode) == ["ws://local-override.example/ws"]
    end

    test "bare value replaces ChainImpl defaults" do
      System.put_env(@env_key, "ws://bare-override.example/ws")
      assert RemoteChain.ws_endpoints(Chains.Diode) == ["ws://bare-override.example/ws"]
    end

    test "plus prefix prepends to ChainImpl defaults" do
      System.put_env(@env_key, "+ws://extra.example/ws")
      result = RemoteChain.ws_endpoints(Chains.Diode)
      assert hd(result) == "ws://extra.example/ws"
      assert Chains.Diode.ws_endpoints() -- result == []
    end

    test "unset env uses ChainImpl list" do
      System.delete_env(@env_key)
      assert RemoteChain.ws_endpoints(Chains.Diode) == Chains.Diode.ws_endpoints()
    end
  end

  describe "ws_endpoints/1 proper list guarantee" do
    defmodule Chains.TestEmptyWs do
      def ws_endpoints, do: []
      def rpc_endpoints, do: []
    end

    defmodule Chains.TestNilWs do
      def ws_endpoints, do: nil
      def rpc_endpoints, do: nil
    end

    setup do
      keys = [
        "REMOTECHAINTEST_CHAINS_TESTEMPTYWS_WS",
        "REMOTECHAINTEST_CHAINS_TESTNILWS_WS",
        "REMOTECHAINTEST_CHAINS_TESTNILWS_RPC"
      ]

      prevs = Map.new(keys, fn k -> {k, System.get_env(k)} end)

      on_exit(fn ->
        Enum.each(prevs, fn
          {k, nil} -> System.delete_env(k)
          {k, v} -> System.put_env(k, v)
        end)
      end)

      :ok
    end

    test "plus prefix returns proper list when underlying ws_endpoints returns [] or nil" do
      System.put_env("REMOTECHAINTEST_CHAINS_TESTEMPTYWS_WS", "+wss://example.com/ws")
      System.put_env("REMOTECHAINTEST_CHAINS_TESTNILWS_WS", "+wss://example.com/ws")

      empty_result = RemoteChain.ws_endpoints(Chains.TestEmptyWs)
      nil_result = RemoteChain.ws_endpoints(Chains.TestNilWs)

      assert empty_result == ["wss://example.com/ws"]
      assert nil_result == ["wss://example.com/ws"]
      assert MapSet.new(empty_result) == MapSet.new(["wss://example.com/ws"])
      assert MapSet.new(nil_result) == MapSet.new(["wss://example.com/ws"])
    end

    test "unset env returns [] when underlying ws_endpoints or rpc_endpoints returns nil" do
      System.delete_env("REMOTECHAINTEST_CHAINS_TESTNILWS_WS")
      System.delete_env("REMOTECHAINTEST_CHAINS_TESTNILWS_RPC")

      assert RemoteChain.ws_endpoints(Chains.TestNilWs) == []
      assert RemoteChain.rpc_endpoints(Chains.TestNilWs) == []
    end
  end

  describe "rpc_endpoints/1 env override" do
    @env_key "CHAINS_DIODE_RPC"

    setup do
      prev = System.get_env(@env_key)

      on_exit(fn ->
        if prev, do: System.put_env(@env_key, prev), else: System.delete_env(@env_key)
      end)

      :ok
    end

    test "bang prefix replaces ChainImpl rpc defaults" do
      System.put_env(@env_key, "!http://local-override.example:3834")
      assert RemoteChain.rpc_endpoints(Chains.Diode) == ["http://local-override.example:3834"]
    end
  end

  describe "frozen?/1" do
    test "returns true for chains that opt in via frozen?/0 (Moonbeam)" do
      assert RemoteChain.frozen?(Chains.Moonbeam)
    end

    test "returns false for chains that do not declare frozen?/0" do
      refute RemoteChain.frozen?(Chains.Diode)
      refute RemoteChain.frozen?(Chains.OasisSapphire)
      refute RemoteChain.frozen?(Chains.Base)
    end

    test "accepts chain_id and chain prefix dispatch" do
      assert RemoteChain.frozen?(Chains.Moonbeam.chain_id())
      assert RemoteChain.frozen?("glmr")
    end
  end

  describe "final_block_number/1" do
    test "returns the chain's declared final block number (Moonbeam)" do
      assert is_integer(RemoteChain.final_block_number(Chains.Moonbeam))

      assert RemoteChain.final_block_number(Chains.Moonbeam) ==
               Chains.Moonbeam.final_block_number()
    end

    test "returns nil for chains that have not declared final_block_number/0" do
      assert RemoteChain.final_block_number(Chains.Diode) == nil
      assert RemoteChain.final_block_number(Chains.OasisSapphire) == nil
      assert RemoteChain.final_block_number(Chains.Base) == nil
    end
  end

  describe "recent_ticket_epochs/3" do
    test "returns both wall-clock and final epochs for frozen chains (Moonbeam)" do
      now_seconds = 693 * Chains.Moonbeam.epoch_duration() + 100

      assert RemoteChain.recent_ticket_epochs(Chains.Moonbeam, 689, now_seconds) ==
               [693, 692, 689, 688]

      assert RemoteChain.recent_ticket_epochs(Chains.Moonbeam.chain_id(), 689, now_seconds) ==
               [693, 692, 689, 688]
    end

    test "returns only chain epochs for active chains" do
      now_seconds = 693 * Chains.Base.epoch_duration() + 100

      assert RemoteChain.recent_ticket_epochs(Chains.Base, 690, now_seconds) == [690, 689]
      assert RemoteChain.recent_ticket_epochs(Chains.Diode, 297, now_seconds) == [297, 296]
    end
  end

  describe "Moonbeam zero-RPC retirement" do
    test "Moonbeam is excluded from live RemoteChain.chains/0 but kept in edge_chains/0" do
      refute Chains.Moonbeam in RemoteChain.chains()
      assert Chains.Moonbeam in RemoteChain.edge_chains()
    end

    test "peaknumber/1, epoch/1, and recent_ticket_epochs/1 return static values without RPC" do
      assert RemoteChain.peaknumber(Chains.Moonbeam) == 16_796_699
      assert RemoteChain.epoch(Chains.Moonbeam) == 689
      assert RemoteChain.final_epoch(Chains.Moonbeam) == 689
      assert RemoteChain.epoch(Chains.Moonbeam.chain_id()) == 689
      assert 689 in RemoteChain.recent_ticket_epochs(Chains.Moonbeam)
      assert TicketStore.epoch() in RemoteChain.recent_ticket_epochs(Chains.Moonbeam)
    end
  end
end
