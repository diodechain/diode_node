# Diode Server
# Copyright 2021-2026 Diode
# Licensed under the Diode License, Version 1.1

defmodule RemoteChain.RPCTest do
  use ExUnit.Case, async: true

  alias RemoteChain.RPC

  describe "decode_rpc_response/1" do
    test "unwraps standard result and error envelopes" do
      assert {:ok, "0x1"} = RPC.decode_rpc_response(%{"jsonrpc" => "2.0", "result" => "0x1"})

      assert {:error, %{"code" => -32000, "message" => "execution reverted"}} =
               RPC.decode_rpc_response(%{
                 "jsonrpc" => "2.0",
                 "error" => %{"code" => -32000, "message" => "execution reverted"}
               })
    end

    test "treats flat Hardhat/Ganache-style error envelopes as errors (bns.exs regression)" do
      # Production crash: rpc_with_retry had no clause for providers that put
      # code/message/data on the JSON-RPC envelope instead of under "error".
      flat = %{
        "code" => -32000,
        "data" => %{
          "0xaf2b464fc5af9e2d78130815b10d050d7d91620f43059850df2ebb7c68e51739" => %{
            "error" => "revert",
            "reason" => "0x",
            "return" => "0x"
          }
        },
        "id" => 8095,
        "jsonrpc" => "2.0",
        "message" => "VM Exception while processing transaction: revert "
      }

      assert {:error, ^flat} = RPC.decode_rpc_response(flat)
    end

    test "passes through disconnect and other unexpected replies" do
      assert {:error, :disconnect} = RPC.decode_rpc_response({:error, :disconnect})
      assert {:error, :timeout} = RPC.decode_rpc_response({:error, :timeout})
      assert {:error, "weird"} = RPC.decode_rpc_response("weird")
    end
  end

  describe "send_raw_transaction/2 Moonbeam rejection" do
    test "rejects Moonbeam submits as transaction_rejected without contacting RPC" do
      assert {:error, :transaction_rejected} =
               RPC.send_raw_transaction(Chains.Moonbeam, "0xdead")
    end
  end

  describe "encode_quantity/1" do
    test "encodes non-negative integers as canonical JSON-RPC QUANTITY" do
      assert RPC.encode_quantity(0) == "0x0"
      assert RPC.encode_quantity(1) == "0x1"
      assert RPC.encode_quantity(15) == "0xf"
      assert RPC.encode_quantity(16) == "0x10"
      assert RPC.encode_quantity(90_000) == "0x15f90"
      assert RPC.encode_quantity(1_000_000) == "0xf4240"
      assert RPC.encode_quantity(10_000_000) == "0x989680"
      assert RPC.encode_quantity(75_683_965) == "0x482d87d"
    end

    test "strips leading zeros and lowercases valid hex strings" do
      assert RPC.encode_quantity("0x0482d87d") == "0x482d87d"
      assert RPC.encode_quantity("0X000F4240") == "0xf4240"
      assert RPC.encode_quantity("0x00") == "0x0"
      assert RPC.encode_quantity("0x0000") == "0x0"
      assert RPC.encode_quantity("0x0") == "0x0"
    end

    test "leaves empty hex prefix and non-hex strings unchanged" do
      assert RPC.encode_quantity("0x") == "0x"
      assert RPC.encode_quantity("0xzz") == "0xzz"
      assert RPC.encode_quantity("latest") == "latest"
    end
  end

  describe "encode_block/1" do
    test "preserves block tags, 32-byte block hashes, and EIP-1898 maps" do
      for tag <- ["latest", "earliest", "pending", "safe", "finalized"] do
        assert RPC.encode_block(tag) == tag
      end

      hash = "0x00" <> String.duplicate("a1", 31)
      assert byte_size(hash) == 66
      assert RPC.encode_block(hash) == hash

      eip1898 = %{"blockHash" => hash}
      assert RPC.encode_block(eip1898) == eip1898
    end

    test "canonicalizes integer and short hex block numbers" do
      assert RPC.encode_block(0) == "0x0"
      assert RPC.encode_block(75_683_965) == "0x482d87d"
      assert RPC.encode_block("0x0482d87d") == "0x482d87d"
      assert RPC.encode_block("0x0000") == "0x0"
    end
  end

  describe "build_call_params/1" do
    test "encodes integer and hex-string quantities and block numbers" do
      assert [params, "0x482d87d"] =
               RPC.build_call_params(
                 to: "0xfbfaf5bff947869490c05d949c1ba5e260d6bd6e",
                 from: "0x0000000000000000000000000000000000000001",
                 data: "0x1234",
                 gas: 1_000_000,
                 gasPrice: 0,
                 value: "0x0010",
                 block: "0x0482d87d"
               )

      assert params == %{
               to: "0xfbfaf5bff947869490c05d949c1ba5e260d6bd6e",
               from: "0x0000000000000000000000000000000000000001",
               data: "0x1234",
               gas: "0xf4240",
               gasPrice: "0x0",
               value: "0x10"
             }
    end

    test "canonicalizes integer block and defaults to latest" do
      assert [%{to: "0x1", data: "0x"}, "0x482d87d"] =
               RPC.build_call_params(to: "0x1", data: "0x", block: 75_683_965)

      assert [%{to: "0x1", data: "0x"}, "latest"] =
               RPC.build_call_params(to: "0x1", data: "0x")
    end
  end
end
