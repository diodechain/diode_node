# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule RemoteChain.NodeProxy do
  @moduledoc """
  Manage websocket connections to the given chain rpc node
  """
  use GenServer, restart: :permanent
  alias DiodeClient.{Base16, Rlp}
  alias RemoteChain.RPCCache
  alias RemoteChain.NodeProxy
  require Logger
  @default_timeout 25_000
  @rate_limit_reconnect_ms 15_000
  @rate_limit_cooldown_ms 60_000
  @max_pool_size 3
  @max_http_fallback_endpoints 3
  @http_fallback_opts [receive_timeout: 5_000, connect_options: [timeout: 3_000]]
  @security_level 1
  @read_only_methods [
    "eth_call",
    "eth_getStorageAt",
    "eth_getBlockByNumber",
    "eth_getBalance",
    "eth_getTransactionCount",
    "eth_getCode",
    "eth_blockNumber",
    "eth_chainId",
    "eth_gasPrice"
  ]

  # A request that has gone unanswered for this multiple of the caller
  # timeout marks its WSConn as unresponsive. By then (5 x 25s = 125s)
  # five generations of callers have already died on their own 25s
  # GenServer.call timeout, so no useful answer can still arrive: the
  # provider accepted the socket data but is not servicing RPCs (zombie
  # connection — the sapphire.oasis.io incident where blocks kept
  # streaming while every request went unanswered for minutes). Evict
  # the connection and let ChainList re-test the URL.
  @watchdog_factor 5

  # How often the watchdog scans the in-flight requests.
  @watchdog_interval_ms @default_timeout

  # A WSConn that has gone this many expected block intervals without a new
  # block is forcibly evicted, even though the socket itself is still alive.
  # Two consecutive ping cycles (each 2 * expected_block_intervall seconds) is
  # the upper bound: WSConn's own :ping handler closes a connection at 10 *
  # expected_block_intervall, so we keep it in the pool for one cycle longer
  # in case it recovers, then evict + ask ChainList to re-test the URL.
  @stale_eviction_intervals 20
  @min_max_block_jump 10_000

  defstruct [
    :chain,
    connections: %{},
    req: 100,
    requests: %{},
    lastblocks: %{},
    lastblock: 0,
    lastblock_at: nil,
    subscriptions: %{},
    log: nil,
    fallback: nil,
    fallback_url: nil,
    cooldowns: %{}
  ]

  def start_link(chain) do
    GenServer.start_link(__MODULE__, %NodeProxy{chain: chain, connections: %{}},
      name: name(chain)
    )
  end

  @impl true
  def init(%NodeProxy{} = state) do
    File.mkdir_p!("logs")
    {:ok, log} = RotatingFile.start_link(file: "logs/#{state.chain}.log", name: nil)
    state = %NodeProxy{state | log: log}
    schedule_watchdog()
    {:ok, ensure_connections(state)}
  end

  @doc false
  def watchdog_timeout_ms(), do: @watchdog_factor * @default_timeout

  @doc false
  def watchdog_interval_ms do
    :persistent_term.get({__MODULE__, :watchdog_interval_ms}, @watchdog_interval_ms)
  end

  @doc false
  def set_watchdog_interval_ms(ms) when is_integer(ms) and ms > 0 do
    :persistent_term.put({__MODULE__, :watchdog_interval_ms}, ms)
  end

  defp schedule_watchdog() do
    Process.send_after(self(), :watchdog, watchdog_interval_ms())
  end

  def rpc(chain, method, params) do
    GenServerDbg.call(name(chain), {:rpc, method, params}, @default_timeout)
  end

  @doc """
  Returns in-flight upstream RPC info for `caller_pid`, if any.

  Used by slow-path diagnostics (e.g. EdgeV2 `Profiler.warn_if_stuck`) to
  report which provider a blocked caller is waiting on.
  """
  def pending_for_caller(chain, caller_pid) do
    try do
      GenServer.call(name(chain), {:pending_for, caller_pid}, 1_000)
    catch
      :exit, _ -> nil
    end
  end

  @doc false
  def pending_request_info(%NodeProxy{requests: requests}, caller_pid) do
    now = System.os_time(:millisecond)

    Enum.find_value(requests, fn {_id, req} ->
      if req.from == caller_pid do
        %{method: req.method, ws_url: req.ws_url, age_ms: now - req.start_ms}
      end
    end)
  end

  def subscribe_block(chain, opts \\ []) do
    GenServer.cast(name(chain), {:subscribe_block, self(), opts})
  end

  def unsubscribe_block(chain) do
    GenServer.cast(name(chain), {:unsubscribe_block, self()})
  end

  @doc """
  Resets lastblock state. Used when the chain is restarted (e.g. anvil in tests)
  so the next block from the chain will be forwarded to RPCCache.
  """
  def reset_lastblock(chain) do
    GenServer.cast(name(chain), :reset_lastblock)
  end

  @impl true
  def handle_call({:rpc, method, params}, from, state) do
    state = ensure_connections(state)

    case pick_connection(state) do
      {:ok, conn} ->
        id = state.req + 1
        state = send_request(state, conn, id, method, params, from)
        {:noreply, %{state | req: id}}

      {:error, :no_ready_connection} ->
        maybe_http_fallback(
          state.chain,
          method,
          params,
          from,
          {:error, :disconnect},
          state.lastblock
        )

        {:noreply, state}
    end
  end

  def handle_call({:pending_for, caller_pid}, _from, state) do
    {:reply, pending_request_info(state, caller_pid), state}
  end

  # Prefer WSConns that finished `handle_connect/2` (see `WSConn.ready?/1`)
  # and are not currently in rate-limit cooldown.
  @doc false
  def pick_connection(%NodeProxy{
        connections: connections,
        fallback: fallback,
        fallback_url: fallback_url,
        cooldowns: cooldowns
      }) do
    now = System.monotonic_time(:millisecond)

    ready_entries =
      connections
      |> Enum.filter(fn {_url, pid} -> RemoteChain.WSConn.ready?(pid) end)

    healthy_ready =
      ready_entries
      |> Enum.reject(fn {url, _pid} -> url_cooling_down?(cooldowns, url, now) end)
      |> Enum.map(fn {_url, pid} -> pid end)

    all_ready = Enum.map(ready_entries, fn {_url, pid} -> pid end)
    fallback_ready? = fallback != nil and RemoteChain.WSConn.ready?(fallback)
    fallback_healthy? = fallback_ready? and not url_cooling_down?(cooldowns, fallback_url, now)

    cond do
      healthy_ready != [] ->
        {:ok, Enum.random(healthy_ready)}

      fallback_healthy? ->
        {:ok, fallback}

      all_ready != [] ->
        {:ok, Enum.random(all_ready)}

      fallback_ready? ->
        {:ok, fallback}

      true ->
        handshaking =
          connections
          |> Map.values()
          |> Enum.filter(&young_handshake?/1)

        case handshaking do
          [] -> {:error, :no_ready_connection}
          pids -> {:ok, Enum.random(pids)}
        end
    end
  end

  @doc false
  def pick_retry_connection(
        %NodeProxy{
          connections: connections,
          fallback: fallback,
          fallback_url: fallback_url,
          cooldowns: cooldowns
        },
        tried_urls,
        tried_conn
      ) do
    now = System.monotonic_time(:millisecond)

    candidates =
      connections
      |> Enum.reject(fn {url, pid} ->
        pid == tried_conn or
          MapSet.member?(tried_urls, url) or
          url_cooling_down?(cooldowns, url, now) or
          not RemoteChain.WSConn.ready?(pid)
      end)

    cond do
      candidates != [] ->
        {url, pid} = Enum.random(candidates)
        {:ok, url, pid}

      fallback != nil and fallback != tried_conn and
        not url_cooling_down?(cooldowns, fallback_url, now) and
        (is_nil(fallback_url) or not MapSet.member?(tried_urls, fallback_url)) and
          RemoteChain.WSConn.ready?(fallback) ->
        {:ok, fallback_url, fallback}

      true ->
        :none
    end
  end

  defp young_handshake?(pid) do
    not RemoteChain.WSConn.ready?(pid) and not RemoteChain.WSConn.handshake_stale?(pid)
  end

  @impl true
  def handle_cast(:ensure_connections, state) do
    {:noreply, ensure_connections(state)}
  end

  def handle_cast(
        {:subscribe_block, pid, opts},
        state = %NodeProxy{subscriptions: subs, lastblock: lastblock}
      ) do
    if opts[:trigger] == true and lastblock > 0 do
      send(pid, {{__MODULE__, state.chain}, :block_number, lastblock})
    end

    if Map.has_key?(subs, pid) do
      {:noreply, state}
    else
      ref = Process.monitor(pid)
      {:noreply, %{state | subscriptions: Map.put(subs, pid, ref)}}
    end
  end

  def handle_cast({:unsubscribe_block, pid}, state = %NodeProxy{subscriptions: subs}) do
    Process.demonitor(subs[pid])
    {:noreply, %{state | subscriptions: Map.delete(subs, pid)}}
  end

  def handle_cast(:reset_lastblock, state = %NodeProxy{}) do
    {:noreply, %{state | lastblock: 0, lastblock_at: nil, lastblocks: %{}}}
  end

  @impl true
  def handle_info(
        {:new_block, ws_url, block_number, header},
        state = %NodeProxy{
          chain: chain,
          lastblocks: lastblocks,
          subscriptions: subs,
          lastblock: lastblock,
          lastblock_at: lastblock_at,
          fallback: fallback,
          fallback_url: fallback_url
        }
      ) do
    now = DateTime.utc_now()

    if implausible_jump?(block_number, lastblock, lastblock_at, chain, now) do
      max_jump = max_block_jump(lastblock_at, chain, now)

      Logger.warning(
        "NodeProxy(#{inspect(chain)}) ignoring implausible block jump from #{ws_url}: #{lastblock} -> #{block_number} (max_jump=#{max_jump})"
      )

      {:noreply, state}
    else
      lastblocks = Map.put(lastblocks, ws_url, {block_number, now})

      # A provider that has been silent for more than the staleness cutoff
      # contributes zero votes to the quorum. Otherwise a single frozen
      # fallback would block every block advance (the us1/Oasis incident).
      live_voter_count =
        Enum.count(lastblocks, fn {_url, {block, lastblock_at}} ->
          block >= block_number and not RemoteChain.WSConn.stale_at?(lastblock_at, chain)
        end)

      # Prefer the cached `lastblocks` entry so the consensus path never makes
      # a `:sys.get_state` call to the fallback pid. Fall back to the WSConn's
      # own `lastblock_at` only when the fallback has never reported a block.
      fallback_live? =
        fallback != nil and
          case Map.get(lastblocks, fallback_url) do
            {_block, lastblock_at} -> not RemoteChain.WSConn.stale_at?(lastblock_at, chain)
            nil -> not RemoteChain.WSConn.stale?(fallback, chain)
          end

      security_level = if fallback_live?, do: @security_level + 1, else: @security_level

      {next_block, next_lastblock_at, publish_header, publish?} =
        next_published_block(
          block_number,
          header,
          lastblock,
          lastblock_at,
          lastblocks,
          live_voter_count,
          security_level,
          chain,
          now
        )

      if publish? do
        pid = :global.whereis_name({RPCCache, chain})

        if pid != :undefined do
          # Sent before the subscriber notifications so the RPCCache can prime
          # its block cache from the subscription header (when present) before
          # any subscriber fetches the block. RPCCache processes messages in
          # order, so the injected entry is guaranteed to be visible first.
          send(pid, {{__MODULE__, chain}, :block_number, next_block, publish_header})
        end

        for {pid, _ref} <- subs do
          send(pid, {{__MODULE__, chain}, :block_number, next_block})
        end
      end

      {:noreply,
       %{state | lastblocks: lastblocks, lastblock: next_block, lastblock_at: next_lastblock_at}}
    end
  end

  def handle_info(:watchdog, state) do
    schedule_watchdog()
    {:noreply, prune_unresponsive_connections(state)}
  end

  def handle_info(
        {:DOWN, _ref, :process, down_pid, reason},
        state = %{subscriptions: subs}
      ) do
    if Map.has_key?(subs, down_pid) do
      subs = Map.delete(subs, down_pid)
      {:noreply, %{state | subscriptions: subs}}
    else
      if reason != :normal do
        Logger.warning(
          "WSConn #{inspect(down_pid)} of #{inspect(state.chain)} disconnected for #{inspect(reason)}"
        )
      end

      {state, delay_ms} =
        if rate_limited_disconnect?(reason) do
          removed_urls = conn_urls_for_pid(state, down_pid)
          state = Enum.reduce(removed_urls, state, &put_cooldown(&2, &1))

          delay =
            if has_available_ws_url?(state),
              do: 0,
              else: @rate_limit_reconnect_ms

          {state, delay}
        else
          {state, 0}
        end

      {:noreply,
       state
       |> remove_connection(down_pid, retry_orphaned?: true)
       |> schedule_ensure_connections(delay_ms)}
    end
  end

  def handle_info(
        {:response, msg_ws_url, %{"id" => id} = response},
        state = %NodeProxy{fallback: fallback}
      ) do
    case Map.pop(state.requests, id) do
      {nil, _} ->
        Logger.warning("No request found for response: #{inspect(response)}")
        {:noreply, state}

      {%{
         from: from,
         start_ms: start_ms,
         method: method,
         params: params,
         conn: conn,
         ws_url: req_ws_url,
         request: request
       } = req, requests} ->
        ws_url = req_ws_url || msg_ws_url
        tried_urls = Map.get(req, :tried_urls, initial_tried_urls(ws_url))
        tried_urls = if ws_url, do: MapSet.put(tried_urls, ws_url), else: tried_urls
        time_ms = System.os_time(:millisecond) - start_ms

        if time_ms > 400 do
          logged_params =
            if method == "dio_edgev2" do
              Base16.decode(hd(params)) |> Rlp.decode!()
            else
              params
            end

          Logger.debug("RPC #{method} #{inspect(logged_params)} via #{ws_url} took #{time_ms}ms")
        end

        state = %{state | requests: requests}

        state =
          if rate_limited_response?(response) and not is_nil(ws_url) do
            state = put_cooldown(state, ws_url)

            if has_available_ws_url?(state) do
              schedule_ensure_connections(state, 0)
            else
              state
            end
          else
            state
          end

        cond do
          rate_limited_response?(response) or transient_rpc_error?(response) ->
            handle_transient_response(
              state,
              id,
              method,
              params,
              from,
              request,
              response,
              tried_urls,
              conn
            )

          fallback != nil and RemoteChain.WSConn.ready?(fallback) and conn != fallback and
              is_fallback_candidate(method, response) ->
            Logger.info("RPC #{method} #{inspect(params)} retrying with fallback")

            next_tried =
              if state.fallback_url,
                do: MapSet.put(tried_urls, state.fallback_url),
                else: tried_urls

            state = send_request(state, fallback, id, method, params, from, next_tried)
            {:noreply, state}

          true ->
            log_rpc_call(state.log, request, response)
            GenServer.reply(from, response)
            {:noreply, state}
        end
    end
  end

  defp handle_transient_response(
         state,
         id,
         method,
         params,
         from,
         request,
         response,
         tried_urls,
         conn
       ) do
    case pick_retry_connection(state, tried_urls, conn) do
      {:ok, retry_url, retry_conn} ->
        Logger.info(
          "RPC #{method} #{inspect(params)} retrying transient error on #{retry_url || inspect(retry_conn)}"
        )

        next_tried = if retry_url, do: MapSet.put(tried_urls, retry_url), else: tried_urls
        state = send_request(state, retry_conn, id, method, params, from, next_tried)
        {:noreply, state}

      :none ->
        log_rpc_call(state.log, request, response)
        maybe_http_fallback(state.chain, method, params, from, response, state.lastblock)
        {:noreply, state}
    end
  end

  defp implausible_jump?(block_number, lastblock, lastblock_at, chain, now)
       when lastblock > 0 and block_number > lastblock do
    block_number - lastblock > max_block_jump(lastblock_at, chain, now)
  end

  defp implausible_jump?(_block_number, _lastblock, _lastblock_at, _chain, _now), do: false

  defp max_block_jump(lastblock_at, chain, now) do
    elapsed = if lastblock_at, do: max(DateTime.diff(now, lastblock_at, :second), 1), else: 1
    max(@min_max_block_jump, div(elapsed * 4, max(chain.expected_block_intervall(), 1)))
  end

  defp next_published_block(
         block_number,
         header,
         lastblock,
         lastblock_at,
         lastblocks,
         live_voter_count,
         security_level,
         chain,
         now
       ) do
    cond do
      live_voter_count >= security_level and block_number > lastblock ->
        {block_number, now, header, true}

      lastblock > 0 and lastblock_at != nil and
          RemoteChain.WSConn.stale_at?(lastblock_at, chain, @stale_eviction_intervals) ->
        live_blocks =
          for {_url, {b, ts}} <- lastblocks,
              not RemoteChain.WSConn.stale_at?(ts, chain),
              do: b

        if length(live_blocks) >= security_level and Enum.all?(live_blocks, &(&1 < lastblock)) do
          recovered = live_blocks |> Enum.sort(:desc) |> Enum.at(security_level - 1)

          Logger.warning(
            "NodeProxy(#{inspect(chain)}) resetting stale poisoned lastblock #{lastblock} -> #{recovered}"
          )

          pub_header = if recovered == block_number, do: header, else: nil
          {recovered, now, pub_header, true}
        else
          {lastblock, lastblock_at, nil, false}
        end

      true ->
        {lastblock, lastblock_at, nil, false}
    end
  end

  def is_fallback_candidate(method, response) do
    result = response["result"]
    error_message = get_in(response, ["error", "message"]) || ""

    cond do
      # -32603 is the Moonbeam code for "State already discarded"
      get_in(response, ["error", "code"]) == -32603 ->
        true

      # Oasis chain error message for block not found
      String.contains?(error_message, "roothash: block not found") ->
        true

      method == "eth_getStorageAt" ->
        result == "0x0000000000000000000000000000000000000000000000000000000000000000"

      method == "eth_getCode" ->
        result == "0x"

      true ->
        Map.has_key?(response, "result") and result == nil
    end
  end

  @doc false
  def rpc_log_status(response) do
    cond do
      Map.has_key?(response, "error") ->
        ":error"

      # Flat error envelope (no nested `"error"` key)
      Map.has_key?(response, "code") and Map.has_key?(response, "message") ->
        ":error"

      true ->
        ":ok"
    end
  end

  @doc false
  def rate_limited_response?(%{"error" => error}) when is_map(error) do
    code = error["code"]
    message = (error["message"] || "") |> to_string() |> String.downcase()

    code in [-32005, -32029, 429] or
      String.contains?(message, "rate limit") or
      String.contains?(message, "too many requests")
  end

  def rate_limited_response?(_), do: false

  @doc false
  def transient_rpc_error?(%{"error" => error} = response) when is_map(error) do
    code = error["code"]
    message = (error["message"] || "") |> to_string() |> String.downcase()

    rate_limited_response?(response) or
      code == -32001 or
      String.contains?(message, "block not found") or
      String.contains?(message, "only serves recent blocks") or
      String.contains?(message, "archive access")
  end

  def transient_rpc_error?(_), do: false

  @doc false
  def read_only_method?(method), do: method in @read_only_methods

  @doc false
  def execution_reverted_error?(error) when is_map(error) do
    code = error["code"]
    message = (error["message"] || "") |> to_string() |> String.downcase()

    code == 3 or String.contains?(message, "execution reverted")
  end

  def execution_reverted_error?(_), do: false

  @doc false
  def pin_latest_block(method, params, lastblock)
      when is_integer(lastblock) and lastblock > 0 and is_list(params) do
    hex = Base16.encode(lastblock, short: true)

    case {method, params} do
      {"eth_getBlockByNumber", ["latest" | rest]} ->
        [hex | rest]

      {m, [arg0, "latest" | rest]}
      when m in ["eth_call", "eth_getBalance", "eth_getTransactionCount", "eth_getCode"] ->
        [arg0, hex | rest]

      {"eth_getStorageAt", [addr, slot, "latest" | rest]} ->
        [addr, slot, hex | rest]

      _ ->
        params
    end
  end

  def pin_latest_block(_method, params, _lastblock), do: params

  @doc false
  def http_fallback_opts(), do: @http_fallback_opts

  defp default_http_rpc(url, method, params) do
    RemoteChain.HTTP.rpc(url, method, params, @http_fallback_opts)
  end

  @doc false
  def run_http_fallback(
        endpoints,
        method,
        params,
        from,
        default_reply,
        rpc_fun \\ &default_http_rpc/3
      ) do
    result =
      Enum.reduce_while(endpoints, nil, fn url, acc ->
        case rpc_fun.(url, method, params) do
          {:ok, nil} ->
            {:cont, %{"jsonrpc" => "2.0", "id" => 1, "result" => nil}}

          {:ok, value} ->
            {:halt, %{"jsonrpc" => "2.0", "id" => 1, "result" => value}}

          {:error, error} ->
            cond do
              execution_reverted_error?(error) ->
                {:halt, %{"jsonrpc" => "2.0", "id" => 1, "error" => error}}

              is_map(error) and Map.has_key?(error, "code") ->
                next_acc =
                  if match?(%{"result" => nil}, acc) do
                    acc
                  else
                    %{"jsonrpc" => "2.0", "id" => 1, "error" => error}
                  end

                {:cont, next_acc}

              true ->
                {:cont, acc}
            end
        end
      end)

    case result do
      %{"result" => _} = ok -> GenServer.reply(from, ok)
      %{"error" => _} = err -> GenServer.reply(from, err)
      _ -> GenServer.reply(from, default_reply)
    end
  end

  defp maybe_http_fallback(chain, method, params, from, default_reply, lastblock) do
    endpoints = RemoteChain.rpc_endpoints(chain)

    if read_only_method?(method) and endpoints != [] do
      pinned_params = pin_latest_block(method, params, lastblock)
      selected = endpoints |> Enum.shuffle() |> Enum.take(@max_http_fallback_endpoints)

      Task.start(fn ->
        run_http_fallback(selected, method, pinned_params, from, default_reply)
      end)

      :spawned
    else
      GenServer.reply(from, default_reply)
      :replied
    end
  end

  defp log_rpc_call(nil, _request, _response), do: :ok

  defp log_rpc_call(log, request, response) do
    ts = DateTime.utc_now() |> DateTime.to_iso8601()
    RotatingFile.write(log, "#{ts} #{request} #{rpc_log_status(response)}\n")
  end

  @doc false
  def send_request(state, conn, id, method, params, from, tried_urls \\ nil) do
    request =
      %{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => method,
        "params" => params
      }
      |> Poison.encode!()

    ws_url = conn_url(state, conn)
    tried_urls = tried_urls || initial_tried_urls(ws_url)
    tried_urls = if ws_url, do: MapSet.put(tried_urls, ws_url), else: tried_urls
    ret = RemoteChain.WSConn.send_request(conn, request)

    if :ok == ret do
      requests =
        Map.put(state.requests, id, %{
          from: from,
          method: method,
          params: params,
          start_ms: System.os_time(:millisecond),
          conn: conn,
          ws_url: ws_url,
          tried_urls: tried_urls,
          request: request
        })

      %{state | requests: requests}
    else
      Logger.warning(
        "Failed to send request to #{inspect(conn)}: #{inspect(request)}: #{inspect(ret)}"
      )

      state = handle_failed_send(state, conn)

      case pick_retry_connection(state, tried_urls, conn) do
        {:ok, retry_url, retry_conn} ->
          next_tried = if retry_url, do: MapSet.put(tried_urls, retry_url), else: tried_urls
          send_request(state, retry_conn, id, method, params, from, next_tried)

        :none ->
          maybe_http_fallback(
            state.chain,
            method,
            params,
            from,
            {:error, :disconnect},
            state.lastblock
          )

          state
      end
    end
  end

  defp initial_tried_urls(nil), do: MapSet.new()
  defp initial_tried_urls(url), do: MapSet.new([url])

  defp put_cooldown(%NodeProxy{cooldowns: cooldowns} = state, url) when is_binary(url) do
    until_ms = System.monotonic_time(:millisecond) + @rate_limit_cooldown_ms
    %{state | cooldowns: Map.put(cooldowns, url, until_ms)}
  end

  defp put_cooldown(state, _url), do: state

  defp prune_expired_cooldowns(%NodeProxy{cooldowns: cooldowns} = state) do
    now = System.monotonic_time(:millisecond)

    active =
      cooldowns
      |> Enum.filter(fn {_url, until_ms} -> until_ms > now end)
      |> Map.new()

    %{state | cooldowns: active}
  end

  defp url_cooling_down?(cooldowns, url, now) when is_binary(url) do
    case Map.get(cooldowns, url) do
      until_ms when is_integer(until_ms) -> until_ms > now
      _ -> false
    end
  end

  defp url_cooling_down?(_cooldowns, _url, _now), do: false

  defp conn_urls_for_pid(
         %NodeProxy{connections: connections, fallback: fallback, fallback_url: fallback_url},
         pid
       ) do
    urls = for {url, p} <- connections, p == pid, do: url
    if fallback == pid and not is_nil(fallback_url), do: [fallback_url | urls], else: urls
  end

  defp has_available_ws_url?(%NodeProxy{chain: chain} = state) do
    state = prune_expired_cooldowns(state)
    urls = MapSet.new(RemoteChain.ws_endpoints(chain))
    cooled_down = MapSet.new(Map.keys(state.cooldowns))
    MapSet.size(MapSet.difference(urls, cooled_down)) > 0
  end

  # See moduledoc in `node_proxy_test.exs` for the `:not_connected` handshake cases.
  @doc false
  def handle_failed_send(state, conn) do
    if not Process.alive?(conn) or RemoteChain.WSConn.ready?(conn) or
         RemoteChain.WSConn.handshake_stale?(conn) do
      state |> close_and_remove(conn) |> schedule_ensure_connections()
    else
      state
    end
  end

  defp remove_connection(
         state = %NodeProxy{
           connections: connections,
           requests: requests,
           fallback: fallback,
           fallback_url: fallback_url,
           lastblocks: lastblocks
         },
         down_pid,
         opts \\ []
       ) do
    {orphaned, remaining} =
      Enum.split_with(requests, fn {_, %{conn: conn}} -> conn == down_pid end)

    removed_urls =
      for {url, pid} <- connections, pid == down_pid, do: url

    removed_urls =
      if fallback == down_pid and not is_nil(fallback_url) do
        [fallback_url | removed_urls]
      else
        removed_urls
      end

    new_connections = Enum.filter(connections, fn {_, pid} -> pid != down_pid end) |> Map.new()
    lastblocks = Map.drop(lastblocks, removed_urls)

    {new_fallback, new_fallback_url} =
      if fallback == down_pid, do: {nil, nil}, else: {fallback, fallback_url}

    state = %{
      state
      | connections: new_connections,
        requests: Map.new(remaining),
        lastblocks: lastblocks,
        fallback: new_fallback,
        fallback_url: new_fallback_url
    }

    if Keyword.get(opts, :retry_orphaned?, false) do
      Enum.reduce(orphaned, state, fn {_id, req}, acc ->
        retry_or_disconnect_orphaned(acc, req, removed_urls, down_pid)
      end)
    else
      Enum.each(orphaned, fn {_id, %{from: from}} ->
        GenServer.reply(from, {:error, :disconnect})
      end)

      state
    end
  end

  defp retry_or_disconnect_orphaned(state, req, removed_urls, down_pid) do
    method = Map.get(req, :method)
    params = Map.get(req, :params)

    if read_only_method?(method) and is_list(params) do
      tried_urls =
        Enum.reduce(removed_urls, Map.get(req, :tried_urls, MapSet.new()), &MapSet.put(&2, &1))

      case pick_retry_connection(state, tried_urls, down_pid) do
        {:ok, retry_url, retry_conn} ->
          next_id = state.req + 1
          next_tried = if retry_url, do: MapSet.put(tried_urls, retry_url), else: tried_urls

          send_request(
            %{state | req: next_id},
            retry_conn,
            next_id,
            method,
            params,
            req.from,
            next_tried
          )

        :none ->
          maybe_http_fallback(
            state.chain,
            method,
            params,
            req.from,
            {:error, :disconnect},
            state.lastblock
          )

          state
      end
    else
      GenServer.reply(req.from, {:error, :disconnect})
      state
    end
  end

  @doc false
  def prune_unresponsive_connections(state = %NodeProxy{requests: requests, chain: chain}) do
    cutoff = System.os_time(:millisecond) - watchdog_timeout_ms()

    unresponsive =
      requests
      |> Enum.filter(fn {_id, req} -> req.start_ms < cutoff end)
      |> Enum.map(fn {_id, req} -> req.conn end)
      |> Enum.uniq()

    if unresponsive == [] do
      state
    else
      state =
        Enum.reduce(unresponsive, state, fn conn, state ->
          Logger.warning(
            "Evicting unresponsive WSConn #{inspect(conn)} for #{inspect(chain)} " <>
              "[#{conn_url(state, conn)}] (request unanswered for > #{watchdog_timeout_ms()}ms)"
          )

          close_and_remove(state, conn)
        end)

      schedule_ensure_connections(state)
    end
  end

  @doc false
  def prune_stale_connections(
        state = %NodeProxy{
          chain: chain,
          connections: connections,
          fallback: fallback,
          fallback_url: fallback_url
        }
      ) do
    pool =
      if fallback_url && fallback,
        do: Map.put(connections, fallback_url, fallback),
        else: connections

    state =
      Enum.reduce(pool, state, fn {url, pid}, state ->
        cond do
          RemoteChain.WSConn.handshake_stale?(pid) ->
            Logger.warning(
              "Evicting handshake-stale WSConn #{inspect(pid)} for #{inspect(state.chain)} [#{url}]"
            )

            close_and_remove(state, pid)

          data_stale?(state, chain, url, pid) ->
            Logger.warning(
              "Evicting data-stale WSConn #{inspect(pid)} for #{inspect(state.chain)} [#{url}] " <>
                "(no new blocks for >#{@stale_eviction_intervals} block intervals)"
            )

            close_and_remove(state, pid)

          true ->
            state
        end
      end)

    # If we removed the fallback, the pool is now operating without one
    # even though the chain config still lists fallback URLs. Schedule a
    # refill so the next fallback URL (or none, if all are stale) takes
    # its place.
    removed_fallback? = fallback != nil and state.fallback == nil

    if removed_fallback? do
      schedule_ensure_connections(state, 0)
    else
      state
    end
  end

  # Whether `url` is associated with a WSConn that has been silent for
  # longer than `@stale_eviction_intervals` block intervals. Uses the
  # cached `lastblocks` entry when present (more accurate than
  # WSConn's `lastblock_at`, which is the connection's last frame), and
  # falls back to the WSConn's own `lastblock_at` via `lastblock_at/1`
  # so a never-blocked connection is still evicted after the cutoff.
  defp data_stale?(%NodeProxy{lastblocks: lastblocks}, chain, url, pid) do
    lastblock_at =
      case Map.get(lastblocks, url) do
        {_block, ts} -> ts
        nil -> RemoteChain.WSConn.lastblock_at(pid)
      end

    RemoteChain.WSConn.stale_at?(lastblock_at, chain, @stale_eviction_intervals)
  end

  defp close_and_remove(state, pid) do
    if Process.alive?(pid) do
      if RemoteChain.WSConn.wsconn_process?(pid) do
        RemoteChain.WSConn.close(pid)
      else
        Process.exit(pid, :kill)
      end
    end

    remove_connection(state, pid)
  end

  defp conn_url(
         %NodeProxy{connections: connections, fallback: fallback, fallback_url: fallback_url},
         conn
       ) do
    Enum.find_value(connections, fn {url, pid} -> if pid == conn, do: url end) ||
      if fallback == conn, do: fallback_url
  end

  defp schedule_ensure_connections(state, delay_ms \\ 0) do
    pid = self()
    key = {__MODULE__, pid, :ensure_connections}

    fun = fn ->
      GenServer.cast(pid, :ensure_connections)
    end

    if delay_ms > 0 do
      # `apply` keeps the first scheduled fire time so repeated 429s don't reset
      # the cooldown (unlike `delay`, which would keep pushing it out forever).
      Debouncer.apply(key, fun, delay_ms)
    else
      Debouncer.immediate(key, fun)
    end

    state
  end

  @doc false
  def rate_limited_disconnect?(reason) do
    message =
      case reason do
        bin when is_binary(bin) ->
          bin

        %WebSockex.RequestError{code: code, message: msg} ->
          "#{code} #{msg}"

        {:error, %WebSockex.RequestError{code: code, message: msg}} ->
          "#{code} #{msg}"

        exc when is_exception(exc) ->
          Exception.message(exc)

        other ->
          inspect(other)
      end
      |> String.downcase()

    limited? =
      String.contains?(message, "429") or String.contains?(message, "too many requests")

    if limited? do
      :persistent_term.put(
        {__MODULE__, :rate_limited_until},
        System.monotonic_time(:millisecond) + @rate_limit_reconnect_ms
      )
    end

    limited?
  end

  @doc false
  def ensure_connections(state = %NodeProxy{chain: chain}) do
    state = prune_stale_connections(state)
    state = prune_expired_cooldowns(state)
    %NodeProxy{connections: connections, fallback: fallback, cooldowns: cooldowns} = state

    # Canonical path: RemoteChain (env) -> ChainImpl -> ChainList.
    # Do not call ChainList directly here; that skips CHAINS_*_WS overrides.
    urls = MapSet.new(RemoteChain.ws_endpoints(chain))
    existing = MapSet.new(Map.keys(connections))
    cooled_down = MapSet.new(Map.keys(cooldowns))
    available_urls = MapSet.difference(urls, cooled_down)
    new_urls = MapSet.difference(available_urls, existing) |> Enum.to_list() |> Enum.shuffle()
    target_size = min(@max_pool_size, MapSet.size(available_urls))

    active_healthy =
      Enum.count(connections, fn {url, _pid} -> not Map.has_key?(cooldowns, url) end)

    fallback_candidates = RemoteChain.ws_fallback_endpoints(chain)

    # The fallback must come exclusively from the explicit CHAINS_*_WS_FALLBACK
    # env var. Falling back to `new_urls` (the regular ws_endpoints pool)
    # raises `security_level` to 2 with a single unique URL, which can lock
    # `lastblock` at 0 if the randomly-chosen fallback URL happens to
    # coincide with an existing connection URL.
    fallback_url =
      case fallback_candidates do
        [] -> nil
        candidates -> List.first(Enum.shuffle(candidates))
      end

    cond do
      active_healthy < target_size and new_urls != [] ->
        new_url = pick_url(available_urls, existing, new_urls)
        pid = RemoteChain.WSConn.start(self(), chain, new_url)
        Process.monitor(pid)
        state = %{state | connections: Map.put(connections, new_url, pid)}
        ensure_connections(state)

      fallback == nil and fallback_url != nil ->
        pid = RemoteChain.WSConn.start(self(), chain, fallback_url)
        Process.monitor(pid)
        state = %{state | fallback: pid, fallback_url: fallback_url}
        ensure_connections(state)

      map_size(connections) == 0 and MapSet.size(urls) > 0 and map_size(cooldowns) > 0 ->
        now = System.monotonic_time(:millisecond)
        next_expiry = cooldowns |> Map.values() |> Enum.min()
        schedule_ensure_connections(state, max(next_expiry - now, 1_000))

      true ->
        state
    end
  end

  # Prefer never-used URLs, then any configured URL not in the live pool
  # (allows reconnecting the same endpoint after eviction).
  defp pick_url(urls, existing, new_urls) do
    cond do
      new_urls != [] ->
        Enum.random(new_urls)

      true ->
        urls
        |> MapSet.difference(existing)
        |> Enum.to_list()
        |> case do
          [] -> nil
          available -> Enum.random(available)
        end
    end
  end

  def name(chain) do
    impl = RemoteChain.chainimpl(chain)
    {:global, {__MODULE__, impl}}
  end
end
