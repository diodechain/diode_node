# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule TicketStoreInitTest do
  use ExUnit.Case, async: false

  alias DiodeClient.{Object.Ticket, Object.TicketV2, Wallet}
  alias Model.TicketSql
  import TicketV2, only: [ticketv2: 1]

  @too_many_bytes 1024 * 1024 * 1024 * 1024 * 1024 + 1

  setup do
    id = System.unique_integer([:positive])
    store_name = :"ticketstore_init_test_#{id}"
    ets_table = :"ticketstore_ets_test_#{id}"
    usage_table = :"ticketstore_usage_test_#{id}"
    value_cache_table = :"ticketstore_value_cache_test_#{id}"

    prev_conn = :persistent_term.get(Db.Tickets, :undefined)

    tmp_dir = Path.join(System.tmp_dir!(), "ticketstore_init_test_#{id}")
    File.mkdir_p!(tmp_dir)
    db_path = Path.join(tmp_dir, "tickets.sq3")

    {:ok, conn} = Exqlite.Sqlite3.open(db_path)
    :persistent_term.put(Db.Tickets, conn)
    TicketSql.init()

    on_exit(fn ->
      if pid = Process.whereis(store_name) do
        GenServer.stop(pid, :normal)
      end

      cleanup_ets_tables([ets_table, usage_table, value_cache_table])
      Exqlite.Sqlite3.close(conn)
      File.rm_rf!(tmp_dir)

      case prev_conn do
        :undefined -> :persistent_term.erase(Db.Tickets)
        old -> :persistent_term.put(Db.Tickets, old)
      end
    end)

    {:ok,
     store_opts: [
       name: store_name,
       ets_table: ets_table,
       usage_table: usage_table,
       value_cache_table: value_cache_table
     ]}
  end

  test "TicketStore starts hibernated with a small heap and deletes too_many_bytes tickets per epoch",
       %{store_opts: store_opts} do
    wallet1 = Wallet.new()
    wallet2 = Wallet.new()
    fleet = <<1::160>>
    server_id = <<2::160>>

    good_epoch_1 = build_ticket(wallet1, fleet, server_id, 100, 4096)
    bad_epoch_1 = build_ticket(wallet2, fleet, server_id, 100, @too_many_bytes)
    bad_epoch_2 = build_ticket(wallet1, fleet, server_id, 101, @too_many_bytes)
    good_epoch_2 = build_ticket(wallet2, fleet, server_id, 101, 8192)

    Enum.each([good_epoch_1, bad_epoch_1, bad_epoch_2, good_epoch_2], &TicketSql.put_ticket/1)
    assert TicketSql.epochs() == [100, 101]

    {:ok, pid} = TicketStore.start_link(store_opts)

    # Give the BEAM a moment to complete post-init hibernation
    Process.sleep(20)
    {:current_function, current_fn} = Process.info(pid, :current_function)

    assert current_fn in [{:gen_server, :loop_hibernate, 4}, {:erlang, :hibernate, 3}]
    {:heap_size, heap_words} = Process.info(pid, :heap_size)
    assert heap_words < 2_000

    assert TicketSql.count(100) == 1
    assert TicketSql.count(101) == 1
    assert TicketSql.find(1, Wallet.address!(wallet1), fleet, 100) != nil
    assert TicketSql.find(1, Wallet.address!(wallet2), fleet, 100) == nil
    assert TicketSql.find(1, Wallet.address!(wallet1), fleet, 101) == nil
    assert TicketSql.find(1, Wallet.address!(wallet2), fleet, 101) != nil
  end

  defp build_ticket(wallet, fleet, server_id, epoch, total_bytes) do
    ticketv2(
      chain_id: 1,
      server_id: server_id,
      total_connections: 1,
      total_bytes: total_bytes,
      local_address: "ticketstore_init_test",
      epoch: epoch,
      fleet_contract: fleet
    )
    |> TicketV2.device_sign(Wallet.privkey!(wallet))
    |> Ticket.with_device_address(Wallet.address!(wallet))
  end

  defp cleanup_ets_tables(tables) do
    for table <- tables do
      if :ets.info(table) != :undefined do
        :ets.delete(table)
      end
    end
  end
end
