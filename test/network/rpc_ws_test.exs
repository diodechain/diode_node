# Diode Server
# Copyright 2021-2026 Diode
# Licensed under the Diode License, Version 1.1
defmodule Network.RpcWsTest do
  use ExUnit.Case, async: true

  describe "websocket_handle/2 ping and pong frames" do
    test "ignores bare :pong frames without crashing" do
      state = %{id: :test}
      assert Network.RpcWs.websocket_handle(:pong, state) == {:ok, state}
    end

    test "ignores {:pong, payload} frames without crashing" do
      state = %{id: :test}
      assert Network.RpcWs.websocket_handle({:pong, "payload"}, state) == {:ok, state}
    end

    test "replies :pong to bare :ping frames" do
      state = %{id: :test}
      assert Network.RpcWs.websocket_handle(:ping, state) == {:reply, :pong, state}
    end

    test "replies {:pong, payload} to {:ping, payload} frames" do
      state = %{id: :test}

      assert Network.RpcWs.websocket_handle({:ping, "payload"}, state) ==
               {:reply, {:pong, "payload"}, state}
    end
  end
end
