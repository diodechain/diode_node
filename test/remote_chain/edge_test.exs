# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule RemoteChain.EdgeTest do
  use ExUnit.Case, async: true
  alias RemoteChain.Edge

  describe "decode_header_field!/4" do
    test "raises descriptive error when a required block header field is nil" do
      assert_raise RuntimeError,
                   "block header field transactionsRoot is nil for chain glmr block 12345",
                   fn ->
                     Edge.decode_header_field!(Chains.Moonbeam, 12_345, "transactionsRoot", nil)
                   end
    end

    test "decodes a hex field when present" do
      assert Edge.decode_header_field!(Chains.Diode, 1, "hash", "0x01") == <<1>>
    end
  end

  describe "decode_header_int!/4" do
    test "raises descriptive error when a required block header integer field is nil" do
      assert_raise RuntimeError,
                   "block header field timestamp is nil for chain sapphire block 99",
                   fn ->
                     Edge.decode_header_int!(Chains.OasisSapphire, 99, "timestamp", nil)
                   end
    end
  end

  describe "wallet_factory_address/1" do
    test "returns the Oasis factory for OasisSapphire" do
      assert Edge.wallet_factory_address(Chains.OasisSapphire) ==
               DiodeClient.Contracts.Factory.address(DiodeClient.Shell.OasisSapphire)
    end

    test "returns the Base factory for Base" do
      assert Edge.wallet_factory_address(Chains.Base) ==
               DiodeClient.Contracts.Factory.address(DiodeClient.Shell.Base)

      assert Edge.wallet_factory_address(Chains.Base) !=
               Edge.wallet_factory_address(Chains.OasisSapphire)
    end
  end

  describe "Moonbeam transaction rejection" do
    test "sendtransaction is rejected as if it reverted" do
      assert ["error", "transaction_rejected"] =
               Edge.handle_async_msg(Chains.Moonbeam, ["sendtransaction", <<1, 2, 3>>], %{})
    end

    test "sendmetatransaction is rejected as if it reverted" do
      assert ["error", "transaction_rejected"] =
               Edge.handle_async_msg(Chains.Moonbeam, ["sendmetatransaction", <<1, 2, 3>>], %{})
    end

    test "rpc eth_sendRawTransaction is rejected as execution reverted" do
      assert ["response", body] =
               Edge.handle_async_msg(
                 Chains.Moonbeam,
                 ["rpc", "eth_sendRawTransaction", ~s(["0xdead"])],
                 %{}
               )

      assert %{"error" => error} = Jason.decode!(body)
      assert error == RemoteChain.execution_reverted_rpc_error()
    end

    test "getblockpeak and getblockheader serve static final block without RPC" do
      final = Chains.Moonbeam.final_block_number()

      assert ["response", ^final] =
               Edge.handle_async_msg(Chains.Moonbeam, ["getblockpeak"], %{})

      assert ["response", header] =
               Edge.handle_async_msg(
                 Chains.Moonbeam,
                 ["getblockheader", DiodeClient.Rlpx.uint2bin(final)],
                 %{}
               )

      assert header["number"] == final
      assert header["timestamp"] == Chains.Moonbeam.final_block_timestamp()
    end
  end

  describe "removed legacy CallPermit metatransactions" do
    test "getmetanonce returns not supported error instead of crashing" do
      assert ["error", "not supported"] =
               Edge.handle_async_msg(Chains.Diode, ["getmetanonce", "latest", <<0::160>>], %{})
    end

    test "sendmetatransaction rejects legacy 9-element CallPermit payload cleanly" do
      payload =
        DiodeClient.Rlp.encode!([
          <<1::160>>,
          <<2::160>>,
          <<0>>,
          <<>>,
          <<100>>,
          <<100>>,
          <<27>>,
          <<1>>,
          <<2>>
        ])

      assert ["error", "unsupported metatransaction"] =
               Edge.handle_async_msg(Chains.Diode, ["sendmetatransaction", payload], %{})
    end
  end

  describe "resolve_storage_root/4" do
    test "returns empty binary without calling get_account_root for EOAs on non-Diode chains" do
      assert Edge.resolve_storage_root(
               Chains.Base,
               "0x0000000000000000000000000000000000000001",
               "0x1",
               <<>>
             ) == <<>>

      assert Edge.resolve_storage_root(
               Chains.Base.chain_id(),
               "0x0000000000000000000000000000000000000001",
               "0x1",
               <<>>
             ) == <<>>
    end
  end
end
