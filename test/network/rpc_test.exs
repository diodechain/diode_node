# Diode Server
# Copyright 2021-2026 Diode
# Licensed under the Diode License, Version 1.1
defmodule Network.RpcTest do
  @moduledoc """
  Regression tests for the `dio_proxy|*` / `dio_proxy2|*` node-to-node
  forwarding in `Network.Rpc`, covering the HTTP call site formerly backed
  by HTTPoison (now Req): JSON-RPC forwarding, gzip decompression, empty
  bodies, unreachable peers, and `dio_proxy2|` reply-signature validation.
  """
  use ExUnit.Case, async: false

  alias DiodeClient.{Base16, Object, Wallet}
  alias DiodeClient.Object.TicketV2, as: Ticket
  import Ticket, only: [ticketv2: 1]

  # Stand-in for a peer Diode node's JSON-RPC endpoint (port 8545 in
  # production) that `execute_proxy_request/5` forwards to.
  defmodule PeerNodePlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Poison.decode!(body)

      if test_pid = opts[:test_pid] do
        send(test_pid, {:peer_request, request, conn.req_headers})
      end

      response = response_body(request, opts)

      conn =
        case opts[:sign] do
          :valid ->
            # Mirrors Network.RpcHttp: sign the (uncompressed) reply body
            signature = DiodeClient.Wallet.sign(Diode.wallet(), "DiodeNodeReply" <> response)

            conn
            |> put_resp_header("x-diode-signature", Base16.encode(signature))
            |> put_resp_header("x-diode-sender", DiodeClient.Wallet.base16(Diode.wallet()))

          :invalid ->
            conn
            |> put_resp_header("x-diode-signature", Base16.encode(<<1, 2, 3, 4>>))
            |> put_resp_header("x-diode-sender", DiodeClient.Wallet.base16(Diode.wallet()))

          _ ->
            conn
        end

      conn =
        if opts[:gzip] do
          conn |> put_resp_header("content-encoding", "gzip")
        else
          conn
        end

      body = if opts[:gzip], do: :zlib.gzip(response), else: response

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(opts[:status] || 200, body)
    end

    defp response_body(_request, opts) do
      if opts[:empty_body] do
        ""
      else
        Poison.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "result" => Keyword.get(opts, :result, %{"ok" => true})
        })
      end
    end
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:plug_cowboy)
    {:ok, _} = Application.ensure_all_started(:req)
    :ok
  end

  test "dio_proxy| forwards the stripped method to the peer node and returns its result" do
    with_peer(
      [result: %{"ip" => "198.51.100.9", "ports" => []}, test_pid: self()],
      fn ->
        {status, envelope} = proxy_request("dio_proxy|dio_checkConnectivity")

        assert status == 200
        assert envelope["id"] == 7
        assert envelope["result"] == %{"ip" => "198.51.100.9", "ports" => []}

        assert_received {:peer_request, request, headers}
        assert request["jsonrpc"] == "2.0"
        assert request["method"] == "dio_checkConnectivity"
        assert request["params"] == []
        assert {"content-type", "application/json"} in headers
        assert Enum.any?(headers, fn {k, v} -> k == "accept-encoding" and v =~ "gzip" end)
      end
    )
  end

  test "dio_proxy| decompresses gzip responses from the peer node" do
    with_peer([gzip: true, result: %{"traffic" => 42}], fn ->
      {status, envelope} = proxy_request("dio_proxy|dio_traffic")

      assert status == 200
      assert envelope["result"] == %{"traffic" => 42}
    end)
  end

  test "dio_proxy| maps an empty peer response body to an empty string result" do
    with_peer([empty_body: true], fn ->
      {status, envelope} = proxy_request("dio_proxy|dio_checkConnectivity")

      assert status == 200
      # Json.prepare! hex-encodes empty binaries as "0x".
      assert envelope["result"] == "0x"
    end)
  end

  test "dio_proxy| returns 502 when the peer node is unreachable" do
    {:ok, _} = Application.ensure_all_started(:req)
    Application.put_env(:diode, :node_rpc_port, 1)
    on_exit(fn -> Application.delete_env(:diode, :node_rpc_port) end)

    {status, envelope} = proxy_request("dio_proxy|dio_checkConnectivity")

    assert status == 502
    assert envelope["result"] == nil
  end

  test "dio_proxy2| accepts a peer response signed by the requested node" do
    with_peer([sign: :valid, result: %{"traffic" => 42}], fn ->
      {status, envelope} = proxy_request("dio_proxy2|dio_traffic")

      assert status == 200
      assert envelope["result"] == %{"traffic" => 42}
    end)
  end

  test "dio_proxy2| rejects a peer response with an invalid signature" do
    with_peer([sign: :invalid, result: %{"traffic" => 42}], fn ->
      {status, envelope} = proxy_request("dio_proxy2|dio_traffic")

      assert status == 400
      assert envelope["result"] == nil
    end)
  end

  test "dio_proxy2| rejects a peer response without signature headers" do
    with_peer([result: %{"traffic" => 42}], fn ->
      {status, envelope} = proxy_request("dio_proxy2|dio_traffic")

      assert status == 400
      assert envelope["result"] == nil
    end)
  end

  describe "frozen chain (Moonbeam 0x504)" do
    @moonbeam_chain_id 1284
    @moonbeam_hex "0x504"

    setup do
      table_created? =
        case :ets.whereis(TicketStore) do
          :undefined ->
            Model.Ets.init(TicketStore)
            true

          _ ->
            false
        end

      on_exit(fn ->
        if table_created? and :ets.whereis(TicketStore) != :undefined do
          :ets.delete(TicketStore)
        end
      end)

      :ok
    end

    test "dio_traffic returns 200 with state: nil and wall-clock epoch_time without Moonbeam NodeProxy" do
      assert :global.whereis_name({RemoteChain.NodeProxy, Chains.Moonbeam}) == :undefined

      epoch = Chains.Moonbeam.final_epoch()
      {ticket, fleet} = moonbeam_ticket(epoch)
      key = {@moonbeam_chain_id, Ticket.device_address(ticket), fleet, epoch}

      Model.Ets.put(TicketStore, {:meta, epoch, @moonbeam_chain_id}, true)
      Model.Ets.put(TicketStore, key, ticket)

      on_exit(fn ->
        if :ets.whereis(TicketStore) != :undefined do
          Model.Ets.remove(TicketStore, key)
          Model.Ets.remove(TicketStore, {:meta, epoch, @moonbeam_chain_id})
        end
      end)

      {status, envelope} =
        Network.Rpc.handle_jsonrpc(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "dio_traffic",
          "params" => [@moonbeam_hex]
        })

      assert status == 200
      result = envelope["result"]
      assert result[:chain_id] == Base16.encode(@moonbeam_chain_id, short: true)
      assert result[:epoch] == Base16.encode(epoch, short: true)

      assert result[:epoch_time] ==
               Base16.encode(epoch * Chains.Moonbeam.epoch_duration(), short: true)

      fleet_key = Base16.encode(fleet, false)

      assert %{state: nil, total_tickets: "0x1", total_bytes: "0x1000"} =
               result[:fleets][fleet_key]
    end

    test "dio_traffic with explicit epoch skips epoch_block RPC for frozen chain" do
      epoch = Chains.Moonbeam.final_epoch() - 1
      Model.Ets.put(TicketStore, {:meta, epoch, @moonbeam_chain_id}, true)

      on_exit(fn ->
        if :ets.whereis(TicketStore) != :undefined do
          Model.Ets.remove(TicketStore, {:meta, epoch, @moonbeam_chain_id})
        end
      end)

      {status, envelope} =
        Network.Rpc.handle_jsonrpc(%{
          "jsonrpc" => "2.0",
          "id" => 2,
          "method" => "dio_traffic",
          "params" => [@moonbeam_hex, Base16.encode(epoch, short: true)]
        })

      assert status == 200
      result = envelope["result"]
      assert result[:chain_id] == Base16.encode(@moonbeam_chain_id, short: true)
      assert result[:epoch] == Base16.encode(epoch, short: true)

      assert result[:epoch_time] ==
               Base16.encode(epoch * Chains.Moonbeam.epoch_duration(), short: true)

      assert result[:fleets] == %{}
    end

    test "dio_tickets returns 200 with epoch_time without Moonbeam NodeProxy" do
      assert :global.whereis_name({RemoteChain.NodeProxy, Chains.Moonbeam}) == :undefined

      epoch = Chains.Moonbeam.final_epoch()
      {ticket, fleet} = moonbeam_ticket(epoch)
      key = {@moonbeam_chain_id, Ticket.device_address(ticket), fleet, epoch}

      Model.Ets.put(TicketStore, {:meta, epoch, @moonbeam_chain_id}, true)
      Model.Ets.put(TicketStore, key, ticket)

      on_exit(fn ->
        if :ets.whereis(TicketStore) != :undefined do
          Model.Ets.remove(TicketStore, key)
          Model.Ets.remove(TicketStore, {:meta, epoch, @moonbeam_chain_id})
        end
      end)

      {status, envelope} =
        Network.Rpc.handle_jsonrpc(%{
          "jsonrpc" => "2.0",
          "id" => 3,
          "method" => "dio_tickets",
          "params" => [@moonbeam_hex]
        })

      assert status == 200
      result = envelope["result"]
      assert result[:chain_id] == Base16.encode(@moonbeam_chain_id, short: true)
      assert result[:epoch] == Base16.encode(epoch, short: true)

      assert result[:epoch_time] ==
               Base16.encode(epoch * Chains.Moonbeam.epoch_duration(), short: true)

      assert Base16.encode(Object.Wire.encode!(ticket)) in result[:tickets]
    end

    defp moonbeam_ticket(epoch) do
      device_wallet = Wallet.new()
      server_wallet = Wallet.new()
      fleet = Base16.decode("0x1111111111111111111111111111111111111111")

      ticket =
        ticketv2(
          chain_id: @moonbeam_chain_id,
          server_id: Wallet.address!(server_wallet),
          total_connections: 1,
          total_bytes: 4096,
          local_address: "moonbeam_rpc_test",
          epoch: epoch,
          fleet_contract: fleet
        )
        |> Ticket.device_sign(Wallet.privkey!(device_wallet))
        |> Ticket.with_device_address(Wallet.address!(device_wallet))

      {ticket, fleet}
    end
  end

  # Forward a proxy request for this node itself so
  # `execute_proxy_request/5` targets `localhost:<mock port>`.
  defp proxy_request(method) do
    Network.Rpc.handle_jsonrpc(%{
      "jsonrpc" => "2.0",
      "id" => 7,
      "method" => method,
      "params" => [Base16.encode(Diode.address())]
    })
  end

  defp with_peer(opts, fun) do
    ref = {__MODULE__, :peer}
    {:ok, _pid} = Plug.Cowboy.http(PeerNodePlug, opts, port: 0, ref: ref)

    old = Application.get_env(:diode, :node_rpc_port)
    Application.put_env(:diode, :node_rpc_port, :ranch.get_port(ref))

    try do
      fun.()
    after
      Plug.Cowboy.shutdown(ref)

      if old do
        Application.put_env(:diode, :node_rpc_port, old)
      else
        Application.delete_env(:diode, :node_rpc_port)
      end
    end
  end
end
