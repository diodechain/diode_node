# Diode Server
# Copyright 2021-2025 Diode
# Licensed under the Diode License, Version 1.1
defmodule Network.PeerHandlerV2Test do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias DiodeClient.Wallet
  alias Network.PeerHandlerV2

  test "on_connect_failed/2 returns :ok for nil node" do
    assert :ok = PeerHandlerV2.on_connect_failed(nil, :timeout)
  end

  test "on_connect_failed/2 logs failure and casts {:failed_node, node} to KademliaLight" do
    node = Wallet.new()

    stubbed? =
      case Process.whereis(KademliaLight) do
        nil ->
          Process.register(self(), KademliaLight)

          on_exit(fn ->
            if Process.whereis(KademliaLight) == self(), do: Process.unregister(KademliaLight)
          end)

          true

        _pid ->
          false
      end

    log =
      capture_log(fn ->
        assert :ok = PeerHandlerV2.on_connect_failed(node, :timeout)
      end)

    assert log =~ "down for: :timeout"

    if stubbed? do
      assert_receive {:"$gen_cast", {:failed_node, ^node}}
    end
  end
end
