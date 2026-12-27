# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Model.TicketSql do
  alias Model.Sql
  alias DiodeClient.Object.Ticket

  defp query!(sql, params \\ []) do
    Sql.query!(__MODULE__, sql, params)
  end

  def init() do
    query!("""
        CREATE TABLE IF NOT EXISTS tickets (
          chain_id INTEGER NOT NULL DEFAULT 0,
          device BLOB,
          fleet BLOB,
          epoch INTEGER,
          ticket BLOB,
          PRIMARY KEY (chain_id, device, fleet, epoch)
        )
    """)

    migrate_add_chain_id!()

    query!("""
        CREATE INDEX IF NOT EXISTS tck_epoch ON tickets (
          epoch
        )
    """)
  end

  defp migrate_add_chain_id!() do
    unless has_column?("chain_id") do
      legacy_rows =
        query!("SELECT device, fleet, epoch, ticket FROM tickets")
        |> Enum.map(fn [device, fleet, epoch, raw_ticket] ->
          decoded = decode_ticket(raw_ticket, device)
          {Ticket.chain_id(decoded), device, fleet, epoch, raw_ticket}
        end)

      query!("BEGIN IMMEDIATE")

      try do
        query!("""
          CREATE TABLE tickets_with_chain (
            chain_id INTEGER NOT NULL DEFAULT 0,
            device BLOB,
            fleet BLOB,
            epoch INTEGER,
            ticket BLOB,
            PRIMARY KEY (chain_id, device, fleet, epoch)
          )
        """)

        for {chain_id, device, fleet, epoch, raw_ticket} <- legacy_rows do
          query!(
            "REPLACE INTO tickets_with_chain (chain_id, device, fleet, epoch, ticket) VALUES(?1, ?2, ?3, ?4, ?5)",
            [chain_id, device, fleet, epoch, raw_ticket]
          )
        end

        query!("DROP TABLE tickets")
        query!("ALTER TABLE tickets_with_chain RENAME TO tickets")
        query!("COMMIT")
      rescue
        exception ->
          _ = query!("ROLLBACK")
          reraise(exception, __STACKTRACE__)
      end
    end
  end

  defp has_column?(column) do
    query!("PRAGMA table_info(tickets)")
    |> Enum.any?(fn [_, name, _type, _notnull, _default, _pk] -> name == column end)
  end

  def put_ticket(ticket) do
    device = Ticket.device_address(ticket)
    chain_id = Ticket.chain_id(ticket)
    ticket_data = BertInt.encode!(ticket)

    query!(
      "REPLACE INTO tickets (chain_id, device, fleet, epoch, ticket) VALUES(?1, ?2, ?3, ?4, ?5)",
      [
        chain_id,
        device,
        Ticket.fleet_contract(ticket),
        Ticket.epoch(ticket),
        ticket_data
      ]
    )

    ticket
  end

  def tickets_raw() do
    query!("SELECT device, fleet, epoch, ticket FROM tickets")
    |> Enum.map(fn [dev, fleet, epoch, ticket] ->
      {dev, fleet, epoch, decode_ticket(ticket, dev)}
    end)
  end

  def epochs() do
    query!("SELECT DISTINCT epoch FROM tickets ORDER BY epoch")
    |> Enum.map(fn [epoch] -> epoch end)
  end

  def tickets(epoch) do
    query!("SELECT device, ticket FROM tickets WHERE epoch = ?1", [epoch])
    |> Enum.map(fn [device, ticket] -> decode_ticket(ticket, device) end)
  end

  def tickets() do
    query!("SELECT device, ticket FROM tickets")
    |> Enum.map(fn [device, ticket] -> decode_ticket(ticket, device) end)
  end

  def find(tck) do
    find(
      Ticket.chain_id(tck),
      Ticket.device_address(tck),
      Ticket.fleet_contract(tck),
      Ticket.epoch(tck)
    )
  end

  def find(device = <<_::160>>, fleet = <<_fl::160>>, epoch) when is_integer(epoch) do
    default_chain = Chains.default_ticket_chain().chain_id()

    find(default_chain, device, fleet, epoch) ||
      case Sql.lookup!(
             __MODULE__,
             "SELECT ticket FROM tickets WHERE device = ?1 AND fleet = ?2 AND epoch = ?3 ORDER BY chain_id DESC LIMIT 1",
             [device, fleet, epoch]
           ) do
        nil -> nil
        ticket -> decode_ticket(ticket, device)
      end
  end

  def find(chain_id, device = <<_::160>>, fleet = <<_fl::160>>, epoch)
      when is_integer(chain_id) and is_integer(epoch) do
    case Sql.lookup!(
           __MODULE__,
           "SELECT ticket FROM tickets WHERE chain_id = ?1 AND device = ?2 AND fleet = ?3 AND epoch = ?4",
           [chain_id, device, fleet, epoch]
         ) do
      nil -> nil
      ticket -> decode_ticket(ticket, device)
    end
  end

  def delete(tck) do
    delete(
      Ticket.chain_id(tck),
      Ticket.device_address(tck),
      Ticket.fleet_contract(tck),
      Ticket.epoch(tck)
    )
  end

  def delete(device = <<_::160>>, fleet = <<_fl::160>>, epoch) when is_integer(epoch) do
    query!(
      "DELETE FROM tickets WHERE device = ?1 AND fleet = ?2 AND epoch = ?3",
      [device, fleet, epoch]
    )
  end

  def delete(chain_id, device = <<_::160>>, fleet = <<_fl::160>>, epoch)
      when is_integer(chain_id) and is_integer(epoch) do
    query!(
      "DELETE FROM tickets WHERE chain_id = ?1 AND device = ?2 AND fleet = ?3 AND epoch = ?4",
      [chain_id, device, fleet, epoch]
    )
  end

  def delete_old(epoch) do
    query!("DELETE FROM tickets WHERE epoch < ?1", [epoch])
  end

  def delete_all() do
    query!("DELETE FROM tickets")
  end

  def count(epoch) do
    [[c]] = query!("SELECT COUNT(*) as c FROM tickets WHERE epoch = ?1", [epoch])
    c
  end

  defp decode_ticket(ticket, device) do
    ticket
    |> BertInt.decode!()
    |> Ticket.normalize()
    |> Ticket.with_device_address(device)
  end
end
