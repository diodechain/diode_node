# Diode Server
# Copyright 2021-2025 Diode
# Licensed under the Diode License, Version 1.1
defmodule Network.CommonTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias DiodeClient.Wallet
  alias Network.Common

  defmodule TimeoutTestHandler do
    def ssl_options(role: :client), do: [verify: :verify_none]

    def on_connect_failed(node_id, reason) do
      if pid = :persistent_term.get({__MODULE__, :notify_pid}, nil) do
        send(pid, {:handler_on_connect_failed, node_id, reason})
      end

      :ok
    end
  end

  defmodule TimeoutGenServer do
    use GenServer

    def init({node_id, port, parent}) do
      {:ok, %{node_id: node_id, port: port, parent: parent}, {:continue, :connect}}
    end

    def handle_continue(:connect, state) do
      callbacks = %{
        do_init: fn s -> {:noreply, s} end,
        on_nodeid: fn id -> send(state.parent, {:on_nodeid, id}) end
      }

      Common.connect_outbound(
        state,
        TimeoutTestHandler,
        state.node_id,
        {127, 0, 0, 1},
        state.port,
        callbacks
      )
    end
  end

  test "handle_client_exit_noreply works when state has no ready map" do
    peer = Wallet.new()
    key = Wallet.address!(peer)

    handler =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    state = %Network.EdgeServer{
      clients: %{
        handler => key,
        key => Common.client_entry(handler, {127, 0, 0, 1}, 12_345)
      }
    }

    assert {:noreply, updated} =
             Common.handle_client_exit_noreply(state, handler, :function_clause, "Network.EdgeV2")

    refute Map.has_key?(updated, :ready)
    refute Map.has_key?(updated.clients, handler)
    refute Map.has_key?(updated.clients, key)
  end

  test "handle_client_exit_noreply updates ready map when present" do
    peer = Wallet.new()
    key = Wallet.address!(peer)

    handler =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    state = %Network.PeerServer{
      clients: %{
        handler => key,
        key => Common.client_entry(handler, {127, 0, 0, 1}, 12_345)
      },
      ready: %{key => handler}
    }

    Network.PeerReadyEts.reset()
    Network.PeerReadyEts.insert(key, handler)

    assert {:noreply, updated} =
             Common.handle_client_exit_noreply(
               state,
               handler,
               :function_clause,
               "Network.PeerHandlerV2"
             )

    assert updated.ready == %{}
    assert Network.PeerReadyEts.read() == %{}
    refute Map.has_key?(updated.clients, handler)
    refute Map.has_key?(updated.clients, key)
  end

  test "PeerReadyEts.read returns empty map when table is missing" do
    Network.PeerReadyEts.reset()
    :ets.delete(:peer_ready_connections)
    assert Network.PeerReadyEts.read() == %{}
    Network.PeerReadyEts.ensure()
    assert :ets.info(:peer_ready_connections) != :undefined
  end

  test "connect_outbound stops normally on ssl.connect timeout and invokes on_nodeid and on_connect_failed" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, {:active, false}, {:ip, {127, 0, 0, 1}}])
    {:ok, {_addr, port}} = :inet.sockname(listen)

    # Accept the TCP connection and hold it open without speaking TLS so ssl.connect times out.
    holder =
      spawn(fn ->
        {:ok, sock} = :gen_tcp.accept(listen)

        receive do
          :close -> :gen_tcp.close(sock)
        end
      end)

    on_exit(fn ->
      :persistent_term.erase({TimeoutTestHandler, :notify_pid})
      send(holder, :close)
      :gen_tcp.close(listen)
    end)

    :persistent_term.put({TimeoutTestHandler, :notify_pid}, self())
    node_id = Wallet.new()
    parent = self()

    log =
      capture_log(fn ->
        {:ok, pid} = GenServer.start(TimeoutGenServer, {node_id, port, parent})
        ref = Process.monitor(pid)
        assert_receive {:on_nodeid, ^node_id}, 8_000
        assert_receive {:handler_on_connect_failed, ^node_id, :timeout}, 8_000
        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 8_000
      end)

    assert log =~ "Connection failed in ssl.connect(): {:error, :timeout}"
    refute log =~ "GenServer terminating"
    refute log =~ "** (stop) time out"
  end

  test "connect_outbound invokes callbacks.on_connect_failed when provided" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, {:active, false}, {:ip, {127, 0, 0, 1}}])
    {:ok, {_addr, port}} = :inet.sockname(listen)
    :gen_tcp.close(listen)

    node_id = Wallet.new()
    parent = self()

    callbacks = %{
      do_init: fn s -> {:noreply, s} end,
      on_nodeid: fn id -> send(parent, {:on_nodeid, id}) end,
      on_connect_failed: fn id, reason ->
        send(parent, {:callback_on_connect_failed, id, reason})
      end
    }

    log =
      capture_log(fn ->
        assert {:stop, :normal, %{ok: true}} =
                 Common.connect_outbound(
                   %{ok: true},
                   TimeoutTestHandler,
                   node_id,
                   {127, 0, 0, 1},
                   port,
                   callbacks
                 )
      end)

    assert_receive {:on_nodeid, ^node_id}
    assert_receive {:callback_on_connect_failed, ^node_id, {:error, :econnrefused}}
    assert log =~ "Connection failed in ssl.connect(): {:error, :econnrefused}"
  end
end
