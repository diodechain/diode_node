# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Network.Rpc do
  require Logger
  alias DiodeClient.{Base16, Object, Object.Ticket, Rlp, Wallet}

  def handle_jsonrpc(rpcs, opts \\ [])

  def handle_jsonrpc(%{"_json" => rpcs}, opts) when is_list(rpcs) do
    handle_jsonrpc(rpcs, opts)
  end

  def handle_jsonrpc(rpcs, opts) when is_list(rpcs) do
    if opts[:connection_state] do
      # dio_ticket/dio_message: process all in current process so Process.put/get works
      body =
        Enum.map(rpcs, fn rpc ->
          {_status, resp} = handle_jsonrpc(rpc, opts)
          resp
        end)

      {200, body}
    else
      [head | rest] = Enum.chunk_every(rpcs, 100)

      tasks =
        Enum.map(rest, fn rpcs ->
          Task.async(fn ->
            Enum.map(rpcs, fn rpc ->
              {_status, body} = handle_jsonrpc(rpc, opts)
              body
            end)
          end)
        end)

      head_body =
        Enum.map(head, fn rpc ->
          {_status, body} = handle_jsonrpc(rpc, opts)
          body
        end)

      rest_body =
        Enum.flat_map(tasks, fn taskref ->
          Task.await(taskref, :infinity)
        end)

      {200, head_body ++ rest_body}
    end
  end

  def handle_jsonrpc(body_params, opts) when is_map(body_params) do
    {id, method} =
      case body_params do
        %{"method" => method, "id" => id} -> {id, method}
        %{"id" => id} -> {id, ""}
        _other -> {0, ""}
      end

    params = Map.get(body_params, "params", [])

    {result, code, error} =
      try do
        execute_rpc(method, params, opts)
      rescue
        e in ErlangError ->
          Logger.error(
            "Network.Rpc: ErlangError #{inspect(e)} in #{inspect({method, params})}: #{inspect(__STACKTRACE__)}"
          )

          {nil, 400, %{"message" => "Bad Request"}}
      catch
        :block_not_found -> {nil, 404, %{"message" => "Block not found"}}
        :not_found -> {nil, 404, %{"message" => "Not found"}}
        :bad_request -> {nil, 400, %{"message" => "Bad request"}}
      end

    if Diode.dev_mode?() do
      if method == "eth_getStorage" do
        Logger.info("#{method} = ...")
      else
        Logger.info("#{method} = #{inspect(result)}")
      end
    end

    {ret, code} =
      if error == nil do
        if not is_map(result) or not Map.has_key?(result, "error") do
          {%{"result" => result}, code}
        else
          {result, code}
        end
      else
        code = if code == 200, do: 400, else: code

        if not is_map(error) do
          {%{"error" => error}, code}
        else
          {error, code}
        end
      end

    envelope =
      %{"id" => {:raw, id}, "jsonrpc" => "2.0"}
      |> Map.merge(ret)
      |> Json.prepare!(big_x: false)

    {code, envelope}
  end

  defp execute([{true, {mod, fun}} | rest], args) do
    case apply(mod, fun, args) do
      nil -> execute(rest, args)
      other -> other
    end
  end

  defp execute([_ | rest], args) do
    execute(rest, args)
  end

  defp execute([], [method | params]) do
    Logger.info("Unhandled RPC: #{inspect({method, params})}")
    result(nil, 422, "Unsupported method")
  end

  def execute_rpc("", _params, _opts) do
    throw(:bad_request)
  end

  def execute_rpc(method, params, opts) do
    apis = [
      {true, {__MODULE__, :execute_std}},
      {true, {__MODULE__, :execute_dio}},
      {is_tuple(opts[:extra]), opts[:extra]}
    ]

    execute(apis, [method, params, opts])
  end

  def execute_std("eth_accounts", _params, _opts) do
    result([])
  end

  def execute_std("eth_getBalance", [address | _block], _opts)
      when address in ["what", "method?"] do
    result(nil, 400, "Bad request")
  end

  def execute_std(method, params, opts)
      when method in [
             "dio_accounts",
             "dio_codeGroups",
             "dio_supply",
             "dio_getPool",
             "eth_call",
             "eth_chainId",
             "eth_estimateGas",
             "eth_gasPrice",
             "eth_getBalance",
             "eth_getBlockByHash",
             "eth_getBlockByNumber",
             "eth_getCode",
             "eth_getCodeHash",
             "eth_getLogs",
             "eth_getTransactionByHash",
             "eth_getTransactionCount",
             "eth_getTransactionReceipt",
             "eth_sendRawTransaction",
             "net_version",
             "eth_pendingTransactions",
             "parity_pendingTransactions",
             "trace_block",
             "trace_replayBlockTransactions"
           ] do
    chain = RemoteChain.diode_l1_fallback()

    params =
      Enum.map(params, fn
        "latest" -> RemoteChain.peaknumber(chain)
        other -> other
      end)

    RemoteChain.RPCCache.rpc(chain, method, params)
    |> remote_rpc_result(method, opts)
  end

  def execute_std(method, params, _opts) do
    case method do
      "web3_clientVersion" ->
        result("Diode Relay Node " <> Diode.Version.description())

      "net_listening" ->
        result(true)

      "eth_getStorage" ->
        [address, ref] = params

        RemoteChain.RPCCache.get_storage(RemoteChain.diode_l1_fallback(), address, ref)
        |> result()

      "eth_getStorageAt" ->
        [address, location, ref] = params

        RemoteChain.RPCCache.get_storage_at(
          RemoteChain.diode_l1_fallback(),
          address,
          location,
          ref
        )
        |> result()

      "eth_blockNumber" ->
        RemoteChain.peaknumber(RemoteChain.diode_l1_fallback())
        |> result()

      "eth_syncing" ->
        result(false)

      "eth_mining" ->
        result(false)

      "eth_hashrate" ->
        result(0)

      "eth_acounts" ->
        result([])

      "eth_coinbase" ->
        result(Diode.address())

      "net_peerCount" ->
        peers = Network.PeerServer.get_connections()
        result(map_size(peers))

      "net_edgeCount" ->
        peers =
          map_size(Network.EdgeServer.get_connections())

        result(peers)

      _ ->
        nil
    end
  end

  @local_dio_methods [
    "dio_network",
    "dio_getObject",
    "dio_getNode",
    "dio_traffic",
    "dio_tickets",
    "dio_usage",
    "dio_usageHistory",
    "dio_checkConnectivity",
    "dio_wireguard_open",
    "dio_wireguard_close",
    "dio_turn_open",
    "dio_version"
  ]

  def local_dio_method?(method) when is_binary(method) do
    method in @local_dio_methods
  end

  def execute_dio(method, params, _opts) do
    case method do
      "dio_edgev2" ->
        hd(params)
        |> Base16.decode()
        |> Rlp.decode!()
        |> Network.EdgeV2.handle_async_msg(nil)
        |> Rlp.encode!()
        |> Base16.encode()
        |> result()

      "dio_getObject" ->
        key = Base16.decode(hd(params))

        case KademliaLight.find_value(key) do
          nil -> result(nil, 404)
          binary -> result(Object.Wire.encode_list!(Object.decode!(binary)))
        end

      "dio_getNode" ->
        node = Base16.decode(hd(params))

        case KademliaLight.find_node_object(node) do
          nil -> result(nil, 404)
          object -> result(Object.Wire.encode_list!(object))
        end

      "dio_traffic" ->
        chain_id_param =
          case params do
            [] -> throw(:bad_request)
            [nil | _] -> throw(:bad_request)
            [param | _] -> param
          end

        chain_id = Base16.decode_int(chain_id_param)
        peak = RemoteChain.peaknumber(chain_id)
        peak_epoch = RemoteChain.epoch(chain_id, peak)

        epoch =
          case params do
            [_chain_id, epoch] when epoch != nil -> Base16.decode_int(epoch)
            [_chain_id, _epoch] -> peak_epoch
            [_chain_id] -> peak_epoch
          end

        frozen? = RemoteChain.frozen?(chain_id)

        block =
          cond do
            frozen? -> nil
            epoch == peak_epoch -> peak
            true -> RemoteChain.chainimpl(chain_id).epoch_block(epoch)
          end

        fleets =
          TicketStore.tickets(chain_id, epoch)
          |> Enum.group_by(&Ticket.fleet_contract(&1))
          |> Enum.map(fn {fleet, tickets} ->
            state =
              if frozen?,
                do: nil,
                else: Contract.Registry.fleet(chain_id, fleet, Base16.encode(block, short: true))

            {fleet,
             %{
               fleet: fleet,
               total_tickets: Enum.count(tickets),
               total_bytes: Enum.map(tickets, &Ticket.total_bytes/1) |> Enum.sum(),
               total_connections: Enum.map(tickets, &Ticket.total_connections/1) |> Enum.sum(),
               total_score: Enum.map(tickets, &Ticket.score/1) |> Enum.sum(),
               state: state
             }}
          end)
          |> Map.new()

        result(%{
          chain_id: chain_id,
          epoch: epoch,
          epoch_time: dio_epoch_time(chain_id, epoch, frozen?),
          fleets: fleets
        })

      "dio_tickets" ->
        chain_id_param =
          case params do
            [] -> throw(:bad_request)
            [nil | _] -> throw(:bad_request)
            [param | _] -> param
          end

        chain_id = Base16.decode_int(chain_id_param)
        peak = RemoteChain.peaknumber(chain_id)
        peak_epoch = RemoteChain.epoch(chain_id, peak)

        epoch =
          case params do
            [_chain_id, epoch] when is_integer(epoch) -> epoch
            [_chain_id, epoch] when is_binary(epoch) -> Base16.decode_int(epoch)
            [_chain_id, epoch] when epoch == nil -> peak_epoch
            [_chain_id] -> peak_epoch
          end

        frozen? = RemoteChain.frozen?(chain_id)

        tickets =
          TicketStore.tickets(chain_id, epoch)
          |> Enum.map(&Object.Wire.encode!/1)
          |> Enum.map(&Base16.encode/1)

        result(%{
          chain_id: chain_id,
          epoch: epoch,
          epoch_time: dio_epoch_time(chain_id, epoch, frozen?),
          tickets: tickets
        })

      "dio_usage" ->
        incoming = Network.Stats.get(:edge_traffic_in)
        outgoing = Network.Stats.get(:edge_traffic_out)

        raw_result(%{
          address: Wallet.address!(Diode.wallet()) |> encode16(),
          name: Diode.Config.get("NAME"),
          uptime: encode16(Diode.uptime()),
          devices: encode16(map_size(Network.EdgeServer.get_connections())),
          incoming: encode16(incoming),
          outgoing: encode16(outgoing),
          total: encode16(incoming + outgoing)
        })

      "dio_usageHistory" ->
        [from, to, stepping] = params

        Network.Stats.get_history(from, to, stepping)
        |> Task.async_stream(fn {time, data} ->
          data =
            Enum.map(data, fn {key, value} ->
              key =
                case key do
                  key when is_atom(key) ->
                    Atom.to_string(key)

                  {key, nil} when is_atom(key) ->
                    "#{key}:nil"

                  {key, address} when is_atom(key) ->
                    "#{key}:#{encode16(address)}"
                end

              {key, value}
            end)
            |> Map.new()

          {time, data}
        end)
        |> Enum.reduce(%{}, fn {:ok, {key, value}}, acc ->
          Map.put(acc, key, value)
        end)
        |> raw_result()

      "dio_network" ->
        local = dio_network_local_entry()

        conns = Network.PeerServer.get_connections()

        connected =
          Enum.map(conns, fn {address, _conn} ->
            %{
              local: false,
              connected: true,
              last_seen: encode16(System.os_time(:second)),
              last_error: encode16(0),
              node_id: encode16(address),
              node:
                case Model.KademliaSql.object(Diode.hash(address)) do
                  nil ->
                    Logger.error("No object found for connected server #{encode16(address)}")
                    nil

                  object ->
                    Object.decode!(object)
                    |> Json.prepare!(big_x: false)
                end,
              retries: encode16(0)
            }
          end)
          |> Enum.filter(fn item -> item.node != nil end)

        KademliaLight.ring_nodes()
        |> Enum.filter(fn item -> not KademliaRing.is_self(item) end)
        |> Enum.map(fn item ->
          address = item.address
          meta = KademliaLight.node_meta(address) || %{}

          node =
            case Model.KademliaSql.object(item.ring_key) do
              nil -> nil
              object -> Object.decode!(object) |> Json.prepare!(big_x: false)
            end

          %{
            local: false,
            connected: Map.has_key?(conns, address),
            last_seen: encode16(meta[:last_connected] || 0),
            last_error: encode16(meta[:last_error] || 0),
            node_id: encode16(address),
            node: node,
            retries: encode16(meta[:failures] || 0)
          }
        end)
        |> Enum.filter(fn item -> item.node != nil end)
        |> Enum.reverse()
        |> Enum.concat(connected)
        |> Enum.reduce(%{}, fn item, acc ->
          Map.put_new(acc, item.node_id, item)
        end)
        |> Map.put(local.node_id, local)
        |> Map.values()
        |> raw_result()

      "dio_checkConnectivity" ->
        Connectivity.query_connectivity()
        |> result()

      "dio_proxy|" <> method ->
        handle_proxy(method, params, [])

      "dio_proxy2|" <> method ->
        handle_proxy(method, params, validate: true)

      "dio_ticket" ->
        [ticket_data] = params
        handle_dio_ticket(ticket_data)

      "dio_message" ->
        # Check if device is authenticated (sender); destination is from params
        if Process.get({:websocket_device, self()}) == nil do
          result(nil, 400, %{"code" => -32000, "message" => "not authenticated"})
        else
          case params do
            [destination_b32, payload_b32] ->
              metadata = %{}

              try do
                destination = Base16.decode(destination_b32)
                payload = Base16.decode(payload_b32)

                # Validate destination is 20 bytes
                if byte_size(destination) != 20 do
                  result(nil, 400, %{"code" => -32602, "message" => "invalid params"})
                else
                  # Send message to destination (first arg is recipient, not sender)
                  case Network.EdgeV2.send_message(destination, payload, metadata) do
                    :ok ->
                      result(nil)

                    :error ->
                      result(nil, 400, %{"code" => -32003, "message" => "insufficient balance"})
                  end
                end
              rescue
                ArgumentError ->
                  result(nil, 400, %{"code" => -32602, "message" => "invalid params"})
              end

            [destination_b32, payload_b32, metadata] when is_map(metadata) ->
              try do
                destination = Base16.decode(destination_b32)
                payload = Base16.decode(payload_b32)

                # Validate destination is 20 bytes
                if byte_size(destination) != 20 do
                  result(nil, 400, %{"code" => -32602, "message" => "invalid params"})
                else
                  # Send message to destination (first arg is recipient, not sender)
                  case Network.EdgeV2.send_message(destination, payload, metadata) do
                    :ok ->
                      result(nil)

                    :error ->
                      result(nil, 400, %{"code" => -32003, "message" => "insufficient balance"})
                  end
                end
              rescue
                ArgumentError ->
                  result(nil, 400, %{"code" => -32602, "message" => "invalid params"})
              end

            _ ->
              result(nil, 400, %{"code" => -32602, "message" => "invalid params"})
          end
        end

      "dio_wireguard_open" ->
        # Check if device is authenticated
        device = Process.get({:websocket_device, self()})

        if device == nil do
          result(nil, 400, %{"code" => -32000, "message" => "not authenticated"})
        else
          case params do
            [hex_public_key] when is_binary(hex_public_key) ->
              try do
                # Decode hex public key to binary
                public_key_binary = Base16.decode(hex_public_key)

                # Validate it's 32 bytes
                if byte_size(public_key_binary) != 32 do
                  result(nil, 400, %{"code" => -32602, "message" => "invalid params"})
                else
                  case WireGuardService.add_peer(device, public_key_binary) do
                    {:ok, session} ->
                      result(wireguard_open_result_for_rpc(session))

                    {:error, :invalid_public_key} ->
                      result(nil, 400, %{"code" => -32602, "message" => "invalid public key"})

                    {:error, {:wireguard, _reason}} ->
                      result(nil, 500, %{"code" => -32000, "message" => "wireguard error"})

                    {:error, :not_enabled} ->
                      result(nil, 503, %{"code" => -32000, "message" => "wireguard not enabled"})

                    other ->
                      Logger.error("Unexpected WireGuard error: #{inspect(other)}")
                      result(nil, 500, %{"code" => -32000, "message" => "wireguard error"})
                  end
                end
              rescue
                ArgumentError ->
                  result(nil, 400, %{"code" => -32602, "message" => "invalid params"})
              end

            _ ->
              result(nil, 400, %{"code" => -32602, "message" => "invalid params"})
          end
        end

      "dio_wireguard_close" ->
        # Check if device is authenticated
        device = Process.get({:websocket_device, self()})

        if device == nil do
          result(nil, 400, %{"code" => -32000, "message" => "not authenticated"})
        else
          WireGuardService.remove_peer(device)
          result(nil)
        end

      "dio_turn_open" ->
        device = Process.get({:websocket_device, self()})

        if device == nil do
          result(nil, 400, %{"code" => -32000, "message" => "not authenticated"})
        else
          case Diode.Turn.issue_credentials(device) do
            {:ok, cred} ->
              result(cred)

            {:error, :not_enabled} ->
              result(nil, 503, %{"code" => -32000, "message" => "turn not enabled"})

            _ ->
              result(nil, 500, %{"code" => -32000, "message" => "turn error"})
          end
        end

      "dio_version" ->
        result(%{
          version: Diode.Version.version(),
          description: Diode.Version.description(),
          features: Diode.features()
        })

      _ ->
        nil
    end
  end

  defp dio_network_local_entry() do
    address = Wallet.address!(Diode.wallet())

    %{
      local: true,
      connected: true,
      last_seen: encode16(System.os_time(:second)),
      last_error: encode16(0),
      node_id: encode16(address),
      node: Diode.self() |> Json.prepare!(big_x: false),
      retries: encode16(0)
    }
  end

  # Json.prepare! encodes bare integers as hex; spec requires JSON number for listen_port.
  defp wireguard_open_result_for_rpc(session) when is_map(session) do
    port = Map.fetch!(session, "listen_port")
    Map.put(session, "listen_port", {:raw, port})
  end

  defp handle_proxy(method, params, opts) do
    case params do
      [] ->
        result(nil, 400)

      [nil | _] ->
        result(nil, 400)

      [node | params] ->
        # Validate that params don't contain nil values for methods that require them
        invalid_params =
          method in ["dio_traffic", "dio_tickets"] and
            params != [] and
            case params do
              [nil | _] -> true
              _ -> false
            end

        if invalid_params do
          result(nil, 400)
        else
          node = Base16.decode(node)
          server = KademliaLight.find_node_object(node)
          handle_proxy_continue(method, params, opts, node, server)
        end
    end
  end

  defp handle_proxy_continue(method, params, opts, node, server) do
    cond do
      method not in [
        "dio_checkConnectivity",
        "dio_getObject",
        "dio_getNode",
        "dio_traffic",
        "dio_tickets",
        "dio_usage",
        "dio_usageHistory"
      ] ->
        result(nil, 400)

      server == nil ->
        result(nil, 404)

      true ->
        execute_proxy_request(node, server, method, params, opts)
    end
  end

  defp execute_proxy_request(node_id, server, method, params, opts) do
    host = if node_id == Diode.address(), do: "localhost", else: Object.Server.host(server)

    request = %{
      "jsonrpc" => "2.0",
      "method" => method,
      "params" => params,
      "id" => 1
    }

    case Req.post(
           "http://#{host}:#{node_rpc_port()}",
           body: Poison.encode!(request),
           headers: [{"content-type", "application/json"}],
           compressed: true,
           decode_body: false,
           retry: false,
           max_redirects: 0
         ) do
      {:ok, %{body: ""}} ->
        result("")

      {:ok, %{body: body, headers: headers}} ->
        # Req normalizes header names to lowercase; flatten multi-values to
        # {name, value} pairs as returned by HTTPoison previously.
        headers = for {name, values} <- headers, value <- values, do: {name, value}

        if opts[:validate] != true or validate_signature(node_id, body, headers) do
          body
          |> Poison.decode!()
          |> Map.get("result")
          |> raw_result()
        else
          result(nil, 400)
        end

      error = {:error, _reason} ->
        Logger.error("Error fetching #{method} from #{host}: #{inspect(error)}")
        result(nil, 502)
    end
  end

  # Diode nodes serve their JSON-RPC API on port 8545 by default (see
  # `Diode.Config` "RPC_PORT"). Overridable so tests can point proxy
  # requests at a local mock server.
  defp node_rpc_port() do
    Application.get_env(:diode, :node_rpc_port, 8545)
  end

  defp validate_signature(node_id, body, headers) do
    node_id = Wallet.from_address(node_id)

    with {"x-diode-sender", sender} <- List.keyfind(headers, "x-diode-sender", 0),
         {"x-diode-signature", signature} <- List.keyfind(headers, "x-diode-signature", 0) do
      sender = Base16.decode(sender)

      Wallet.address!(node_id) == sender and
        Wallet.verify(node_id, "DiodeNodeReply" <> body, Base16.decode(signature))
    else
      _ ->
        false
    end
  end

  def decode_opts(opts) do
    Enum.map(opts, fn {key, value} ->
      value =
        case {key, value} do
          {_key, nil} -> nil
          {"to", _value} -> Base16.decode(value)
          {"from", _value} -> Base16.decode(value)
          {"data", _value} -> Base16.decode(value)
          {_key, _value} -> Base16.decode_int(value)
        end

      {key, value}
    end)
    |> Map.new()
  end

  defp raw_result(result, code \\ 200, error \\ nil) do
    {{:raw, result}, code, error}
  end

  defp result(result, code \\ 200, error \\ nil) do
    {result, code, error}
  end

  defp remote_rpc_result(%{"result" => %{"nonce" => _nonce} = result}, method, opts)
       when method in ["eth_getBlockByNumber", "eth_getBlockByHash"] do
    if opts[:strip_nonce] do
      result
      |> Map.put("nonce", "0x0000000000000000")
      |> Map.put(
        "logsBloom",
        "0x00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
      )
    else
      result
    end
    |> result()
  end

  defp remote_rpc_result(result, _method, _opts) do
    case result do
      %{"message" => "Not found"} -> throw(:not_found)
      %{"result" => result} -> result(result)
      %{"error" => error} -> result(nil, 400, error)
    end
  end

  defp dio_epoch_time(chain_id, epoch, true) do
    epoch * RemoteChain.chainimpl(chain_id).epoch_duration()
  end

  defp dio_epoch_time(chain_id, epoch, false) do
    RemoteChain.blocktime(chain_id, RemoteChain.chainimpl(chain_id).epoch_block(epoch))
  end

  defp encode16(nil), do: nil
  defp encode16(value), do: Base16.encode(value, false)

  defp handle_dio_ticket(ticket_data) do
    with {:ok, ticket_rlp} <- decode_ticket_hex(ticket_data),
         {:ok, ticket} <- Network.TicketSubmission.decode_rlp_ticket(ticket_rlp),
         {:ok, wallet} <- device_wallet_from_ticket(ticket),
         {:ok, _bytes} <-
           Network.TicketSubmission.submit(ticket, wallet,
             version: 1000,
             reset_usage?: Process.get({:websocket_ticket_submitted, self()}) != true
           ) do
      device_address = Wallet.address!(wallet)
      fleet = Ticket.fleet_contract(ticket)
      Process.put({:websocket_device, self()}, device_address)
      Process.put({:websocket_ticket_submitted, self()}, true)
      PubSub.subscribe({:edge, device_address})
      Network.RpcWsTicketBilling.on_ticket_accepted(device_address, fleet)
      result(nil)
    else
      {:error, message} when is_binary(message) ->
        ticket_error(message)

      {:error, "too_low", last, usage} ->
        with {:ok, wallet} <- device_wallet_from_ticket(last) do
          ticket_error("too_low", Network.TicketSubmission.too_low_data(last, wallet, usage))
        else
          {:error, message} -> ticket_error(message)
        end

      {:error, message, _extra} when is_binary(message) ->
        ticket_error(message)
    end
  end

  defp decode_ticket_hex(ticket_data) do
    {:ok, Rlp.decode!(Base16.decode(ticket_data))}
  rescue
    _ -> {:error, "invalid ticket"}
  end

  defp device_wallet_from_ticket(ticket) do
    wallet =
      case Ticket.mod(ticket) do
        DiodeClient.Object.TicketV2 -> DiodeClient.Object.TicketV2.device_wallet(ticket)
        _ -> Wallet.from_address(Ticket.device_address(ticket))
      end

    {:ok, wallet}
  rescue
    _ -> {:error, "invalid ticket"}
  end

  defp ticket_error(message, data \\ nil) do
    error = %{"code" => -32001, "message" => message}
    error = if data, do: Map.put(error, "data", data), else: error
    result(nil, 400, error)
  end
end
