# Diode Server
# Copyright 2021-2025 Diode
# Licensed under the Diode License, Version 1.1
defmodule Chains.BaseTest do
  use ExUnit.Case, async: true

  test "Chains.Base chain metadata" do
    assert Chains.Base.chain_id() == 8453
    assert Chains.Base.expected_block_intervall() == 2
    assert Chains.Base.chain_prefix() == "base"
    assert RemoteChain.chainimpl(Chains.Base) == Chains.Base
  end

  test "Chains.Base exposes contract addresses" do
    assert Chains.Base.registry_address() ==
             DiodeClient.Base16.decode("0xfbfAF5BfF947869490C05d949c1BA5e260D6bd6E")

    assert Chains.Base.developer_fleet_address() ==
             DiodeClient.Base16.decode("0x5c6ED819886b77017baAf81ef0E7abEAcb17bD1D")

    assert Contract.NodeRegistry.chain_id() == Chains.Base.chain_id()

    assert Contract.NodeRegistry.address() ==
             DiodeClient.Base16.decode("0xBC7a66a80E760dD0D84f6e39Df6cfD937C6c94F6")

    assert Contract.NodeRegistry.token() ==
             DiodeClient.Base16.decode("0x2bDC3e3441Dd5540eA50920C158405Ccd5727De2")

    assert Chains.Moonbeam.developer_fleet_address() ==
             DiodeClient.Base16.decode("0x8aFe08d333f785C818199a5bdc7A52ac6Ffc492A")
  end

  test "CallPermitAdapter only enables Moonbeam CallPermit precompile" do
    refute CallPermitAdapter.supports_call_permit?(Chains.Base)
    refute CallPermitAdapter.supports_call_permit?(Chains.Diode)
    refute CallPermitAdapter.supports_call_permit?(Chains.OasisSapphire)
    assert CallPermitAdapter.supports_call_permit?(Chains.Moonbeam)
  end

  test "Contract.Registry exposes RelayRewards, RelayWithdraw, and EndEpochForFleet ABI selectors" do
    node_addr = DiodeClient.Base16.decode("0x0000000000000000000000000000000000000001")
    fleet_addr = Chains.Base.developer_fleet_address()

    withdraw_tx =
      DiodeClient.ABI.encode_call("RelayWithdraw", ["address"], [node_addr])

    end_epoch_tx =
      DiodeClient.ABI.encode_call("EndEpochForFleet", ["address"], [fleet_addr])

    relay_rewards_call =
      DiodeClient.ABI.encode_call("RelayRewards", ["address"], [node_addr])

    assert binary_part(withdraw_tx, 0, 4) ==
             binary_part(DiodeClient.Hash.keccak_256("RelayWithdraw(address)"), 0, 4)

    assert binary_part(end_epoch_tx, 0, 4) ==
             binary_part(DiodeClient.Hash.keccak_256("EndEpochForFleet(address)"), 0, 4)

    assert binary_part(relay_rewards_call, 0, 4) ==
             binary_part(DiodeClient.Hash.keccak_256("RelayRewards(address)"), 0, 4)

    assert Code.ensure_loaded?(Contract.Registry)
    assert function_exported?(Contract.Registry, :relay_rewards, 2)
    assert function_exported?(Contract.Registry, :relay_withdraw_tx, 2)
    assert function_exported?(Contract.Registry, :end_epoch_for_fleet_tx, 2)
  end

  test "Chains.Base.additional_endpoints includes verified public WSS and HTTP endpoints" do
    endpoints = Chains.Base.additional_endpoints()

    for wss <- [
          "wss://base-rpc.publicnode.com",
          "wss://base.gateway.tenderly.co",
          "wss://base.drpc.org",
          "wss://base-rpc.blockreq.com/v1/rpc/public"
        ] do
      assert wss in endpoints
    end

    for http <- [
          "https://mainnet.base.org",
          "https://base-rpc.publicnode.com",
          "https://base.drpc.org",
          "https://base.gateway.tenderly.co",
          "https://base-rpc.blockreq.com/v1/rpc/public",
          "https://base.public.blockpi.network/v1/rpc/public"
        ] do
      assert http in endpoints
    end
  end
end
