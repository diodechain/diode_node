# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
require Logger

defmodule Diode do
  use Application
  alias DiodeClient.{Base16, Hash, Object, Wallet}

  def start(type, args) do
    if Application.get_env(:diode, :no_start) do
      Supervisor.start_link([], strategy: :rest_for_one, name: Diode.Supervisor)
    else
      do_start(type, args)
    end
  end

  @env Mix.env()

  def env() do
    :persistent_term.get(:env, @env)
  end

  defp do_start(_type, args) do
    :erlang.system_flag(:backtrace_depth, 30)
    Diode.Config.configure()

    puts("====== ENV #{env()} ======")
    puts("Build       : #{Diode.Version.description()}")
    puts("Edge2   Port: #{Enum.join(edge2_ports(), ",")}")
    puts("Peer2   Port: #{peer2_port()}")
    puts("RPC     Port: #{rpc_port()}")
    puts("RPC SSL Port: #{rpcs_port()}")
    puts("Data Dir : #{data_dir()}")

    # Ensure data directory exists
    File.mkdir_p(data_dir())

    if System.get_env("COOKIE") do
      :erlang.set_cookie(String.to_atom(System.get_env("COOKIE")))
      puts("Cookie   : #{System.get_env("COOKIE")}")
    end

    # Remove old cache file if still present,
    # new file is at data_dir("remoterpc.cache")
    if File.exists?("remoterpc_cache") do
      File.rm("remoterpc_cache")
    end

    with [port | _] <- edge2_ports() do
      System.put_env("SEED_LIST", "localhost:#{port}")
    end

    puts("")

    children =
      [
        LocalLock,
        Chains.epoch_block_cache_spec(),
        {BinaryLRU, [name: :memory_cache, max_memory_size: 100_000_000]},
        {Exqlite.LRU, [file_path: Diode.data_dir("lru.sq3"), mmap_size: 1024_000_000]},
        Stats,
        {Exqlite.LRU, [name: Network.Stats.LRU, file_path: Diode.data_dir("network_stats.sq3")]},
        supervisor(Model.Sql),
        TicketStore,
        Network.Stats,
        Cron,
        supervisor(Channels),
        {PubSub, args},
        Network.PortManager
      ] ++ wireguard_children() ++ turn_children()

    with {:ok, pid} <-
           Supervisor.start_link(children, strategy: :rest_for_one, name: Diode.Supervisor) do
      for file <- ["remoterpc.cache", "network_stats.dets+"] do
        file = Diode.data_dir(file)
        File.rm(file)
        File.rm(file <> ".tmp")
        File.rm(file <> ".tmp.idx")
      end

      cache = %Exqlite.LRU{}
      cache = CacheChain.new(BinaryLRU.handle(:memory_cache), cache)

      [
        Enum.map(RemoteChain.chains(), fn chain ->
          supervisor(RemoteChain.Sup, [chain, [cache: cache]], {RemoteChain.Sup, chain})
        end),
        Network.PeerServer.child(peer2_port()),
        supervisor(
          Supervisor,
          [network_children(), [strategy: :one_for_one, name: Network]],
          Network
        ),
        worker(KademliaLight, [args])
      ]
      |> List.flatten()
      |> Enum.each(fn child ->
        Logger.info("Starting child: #{inspect(child)}")

        {time, {:ok, _}} =
          :timer.tc(fn ->
            Supervisor.start_child(pid, child)
          end)

        Logger.info("Child started in #{time}ms: #{inspect(child)}")
      end)

      Logger.info("Supervisor started")
      {:ok, pid}
    end
  end

  def network_children() do
    host = Diode.Config.get("HOST")

    [
      Network.EdgeServer.child(edge2_ports()),
      rpc_api(:http, port: rpc_port()),
      if host != nil and acme_ip_cert_eligible?(host) do
        ssl_opts =
          try do
            CertMagex.ssl_opts(host)
          rescue
            _ ->
              []
          end

        rpc_api(:https, [port: rpcs_port(), sni_fun: &CertMagex.sni_fun/1] ++ ssl_opts)
      else
        rpc_api(:https, port: rpcs_port(), sni_fun: &CertMagex.sni_fun/1)
      end
    ]
  end

  # Let's Encrypt / ACME will not issue for these; skip ssl_opts(host) to avoid startup crash.
  defp acme_ip_cert_eligible?(host) when is_binary(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {_, _, _, _} = ip4} ->
        not unroutable_ipv4?(ip4)

      {:ok, _} ->
        true

      {:error, _} ->
        true
    end
  end

  defp unroutable_ipv4?({10, _, _, _}), do: true
  defp unroutable_ipv4?({172, b, _, _}) when b >= 16 and b <= 31, do: true
  defp unroutable_ipv4?({192, 168, _, _}), do: true
  defp unroutable_ipv4?({169, 254, _, _}), do: true
  defp unroutable_ipv4?({127, _, _, _}), do: true
  # RFC6598 shared address space
  defp unroutable_ipv4?({100, b, _, _}) when b >= 64 and b <= 127, do: true
  defp unroutable_ipv4?(_), do: false

  defp wireguard_children() do
    if wireguard_enabled?() do
      [WireGuardService]
    else
      []
    end
  end

  defp turn_children() do
    if turn_enabled?() do
      [supervisor(Diode.Turn.Supervisor)]
    else
      []
    end
  end

  defp turn_enabled?(), do: Diode.Turn.turn_enabled?()

  defp wireguard_enabled?() do
    enabled = Diode.Config.get("WIREGUARD_ENABLED")
    enabled in ~w(1 true)
  end

  def any_ip() do
    case :persistent_term.get(:any_ip, nil) do
      nil ->
        ip = if ipv6?(), do: {0, 0, 0, 0, 0, 0, 0, 0}, else: {0, 0, 0, 0}
        :persistent_term.put(:any_ip, ip)
        ip

      ip ->
        ip
    end
  end

  defp ipv6?() do
    case :gen_tcp.connect({0, 0, 0, 0, 0, 0, 0, 0}, 0, []) do
      {:error, :econnrefused} ->
        true

      {:ok, port} ->
        :gen_tcp.close(port)
        true

      {:error, :eaddrnotavail} ->
        false

      {:error, :enetunreach} ->
        false

      {:error, other} ->
        Logger.warning("Unhandled ipv6 detection error: #{inspect(other)}")
        false
    end
  end

  def start_client_network() do
    for child <- network_children() do
      Supervisor.start_child(Network, child)
    end
  end

  def stop_client_network() do
    for child <- Supervisor.which_children(Network) do
      Supervisor.terminate_child(Network, elem(child, 0))
    end
  end

  defp worker(module, args) do
    %{id: module, start: {Diode, :start_worker, [module, args]}}
  end

  defp supervisor(module, args \\ [], id \\ nil) do
    %{
      id: id || module,
      start: {Diode, :start_worker, [module, args]},
      shutdown: :infinity,
      type: :supervisor
    }
  end

  def start_worker(module, args) do
    # puts("Starting #{module}...")

    case :timer.tc(module, :start_link, args) do
      {_t, {:ok, pid}} ->
        # puts("=======> #{module} loaded after #{Float.round(t / 1_000_000, 3)}s")
        {:ok, pid}

      {_t, other} ->
        puts("=======> #{module} failed with: #{inspect(other)}")
        other
    end
  end

  def puts(string) do
    if not test_mode?(), do: IO.puts(string)
  end

  defp rpc_api(scheme, opts) do
    dispatch =
      {:_, [{"/ws", Network.RpcWs, []}, {:_, Plug.Cowboy.Handler, {Network.RpcHttp, []}}]}

    opts =
      [ip: any_ip(), compress: not Diode.dev_mode?(), dispatch: [dispatch]]
      |> Keyword.merge(opts)

    {Plug.Cowboy, scheme: scheme, plug: Network.RpcHttp, options: opts}
  end

  def dev_mode?() do
    env() == :dev or env() == :test
  end

  def test_mode?() do
    env() == :test
  end

  def trace?() do
    true == :persistent_term.get(:trace, false)
  end

  def trace(enabled) when is_boolean(enabled) do
    :persistent_term.put(:trace, enabled)
  end

  @doc "Number of bytes the server is willing to send without payment yet."
  def ticket_grace() do
    :persistent_term.get(:ticket_grace, 1024 * 40_960)
  end

  def ticket_grace(bytes) when is_integer(bytes) do
    :persistent_term.put(:ticket_grace, bytes)
  end

  def hash(bin) do
    # Ethereum is using KEC instead ...
    Hash.sha3_256(bin)
  end

  def wallet() do
    Model.CredSql.wallet()
  end

  def address() do
    Wallet.address!(wallet())
  end

  def data_dir(file \\ "") do
    Path.join(Diode.Config.get("DATA_DIR"), file)
  end

  def rpc_port() do
    Diode.Config.get_int("RPC_PORT")
  end

  def rpcs_port() do
    Diode.Config.get_int("RPCS_PORT")
  end

  def edge2_ports() do
    Diode.Config.get("EDGE2_PORT")
    |> String.trim()
    |> String.split(",", trim: true)
    |> Enum.map(fn port -> String.to_integer(String.trim(port)) end)
  end

  def peer2_port() do
    Diode.Config.get_int("PEER2_PORT")
  end

  def default_peer2_port(), do: 51055

  def default_peer_list() do
    Diode.Config.get("DEFAULT_PEER_LIST")
    |> String.split(" ", trim: true)
    |> Enum.reject(fn item -> item == "none" end)
  end

  def default_peer_ids() do
    for peer_server <- default_peer_list() do
      case URI.parse(peer_server) do
        %URI{userinfo: nil} -> nil
        %URI{userinfo: node_id} -> Wallet.from_address(Base16.decode(node_id))
      end
    end
    |> Enum.reject(fn item -> item == nil end)
  end

  def self() do
    Globals.get(:self_ticket) ||
      Globals.locked(:self_ticket, fn ->
        Globals.get(:self_ticket) || update_self()
      end)
  end

  defp update_self() do
    self_ticket =
      Diode.Config.get("HOST")
      |> Object.Server.new(hd(edge2_ports()), peer2_port(), Diode.Version.version(), [
        ["tickets", TicketStore.epoch_score()],
        ["uptime", Diode.uptime()],
        ["features", Diode.features()],
        ["time", System.os_time()],
        ["name", Diode.Config.get("NAME")],
        ["block", RemoteChain.peaknumber(Chains.default_ticket_chain())]
      ])
      |> Object.Server.sign(Wallet.privkey!(Diode.wallet()))

    Globals.set(:self_ticket, self_ticket)
  end

  def broadcast_self() do
    Debouncer.immediate(
      :broadcast_self,
      fn ->
        KademliaLight.store(update_self())
      end,
      10_000
    )
  end

  def maybe_import_key() do
    paths =
      ["priv", System.get_env("CERT_PATH", ""), System.get_env("PARENT_CWD", "")]
      |> Enum.uniq()
      |> Enum.map(&Path.absname/1)

    Logger.info("maybe_import_key: Checking #{inspect(paths)}'")

    for path <- paths do
      with {:ok, privkey} <- File.read(Path.join(path, "privkey.pem")),
           {:ok, pubcert} <- File.read(Path.join(path, "fullchain.pem")) do
        Logger.info("maybe_import_key: Importing cert from '#{path}'")
        CertMagex.insert(privkey, pubcert)
      end
    end
  end

  def features() do
    flags =
      for {flag, pred} <-
            [{"turn", &turn_feature_ready?/0}, {"wg_exit", &wg_exit_feature_ready?/0}],
          pred.(),
          do: flag

    Enum.join(flags, ",")
  end

  defp turn_feature_ready? do
    Diode.Turn.turn_enabled?() and TurnService.operational?()
  end

  defp wg_exit_feature_ready? do
    with true <- wireguard_enabled?(),
         pid when is_pid(pid) <- Process.whereis(WireGuardService),
         true <- WireGuardService.exit_bringup_ok?(),
         {:ok, _} <- WireGuardNat.default_egress_device(),
         true <- snap_wg_plugs_ok?() do
      true
    else
      _ -> false
    end
  end

  defp running_in_snap? do
    case System.get_env("SNAP_NAME") do
      n when is_binary(n) and n != "" -> true
      _ -> false
    end
  end

  defp snap_plug_connected?(plug) when is_binary(plug) do
    exe = System.find_executable("snapctl")

    if exe == nil do
      false
    else
      match?({_, 0}, System.cmd(exe, ["is-connected", plug], stderr_to_stdout: true))
    end
  end

  # network-control: WireGuard interface + routes; firewall-control: iptables when auto-NAT is on.
  defp snap_wg_plugs_ok? do
    cond do
      not running_in_snap?() ->
        true

      not snap_plug_connected?("network-control") ->
        false

      WireGuardNat.auto_nat_disabled?() ->
        true

      not snap_plug_connected?("firewall-control") ->
        false

      true ->
        true
    end
  end

  def uptime() do
    {uptime, _} = :erlang.statistics(:wall_clock)
    uptime
  end
end
