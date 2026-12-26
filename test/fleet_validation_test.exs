# Diode Server
# Copyright 2021-2025 Diode
# Licensed under the Diode License, Version 1.1
defmodule FleetValidationTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias DiodeClient.{ABI, Object.TicketV2, Wallet}
  alias Model.Ets
  import TicketV2, only: [ticketv2: 1]

  @base_id Chains.Base.chain_id()
  @moonbeam_id Chains.Moonbeam.chain_id()

  setup do
    Model.FleetSql.init()
    Model.FleetSql.delete_all()

    on_exit(fn ->
      Application.delete_env(:diode, :fleet_validation_contract_fn)
      Application.delete_env(:diode, :fleet_validation_registry_fn)
    end)

    :ok
  end

  test "ABI bool decodes to integer values" do
    assert [1] = ABI.decode_args(["bool"], ABI.encode_args(["bool"], [true]))
    assert [0] = ABI.decode_args(["bool"], ABI.encode_args(["bool"], [false]))
  end

  test "GetFleet bool field decodes to integer exists" do
    encoded =
      ABI.encode_args(
        ["(bool, uint256, uint256, uint256, uint256, uint256)"],
        [[true, 0, 0, 0, 0, 0]]
      )

    [[exists, _current_balance, _, _, _, _]] =
      ABI.decode_args(["(bool, uint256, uint256, uint256, uint256, uint256)"], encoded)

    assert exists == 1
  end

  test "ensure_valid stores registry_exists and stake for Base when GetFleet returns integer exists" do
    fleet = Chains.Base.developer_fleet_address()
    now = System.os_time(:second)
    large_stake = 1_099_000_000_000_000_000_000

    Model.FleetSql.upsert(%{
      chain_id: @base_id,
      fleet: fleet,
      is_contract: 1,
      registry_exists: 0,
      stake: 0,
      contract_checked_at: now,
      registry_checked_at: 0,
      stake_checked_at: 0
    })

    Application.put_env(:diode, :fleet_validation_registry_fn, fn _chain_id, _fleet ->
      %{
        exists: 1,
        currentBalance: large_stake,
        withdrawRequestSize: 0,
        withdrawableBalance: 0,
        currentEpoch: 0,
        score: 0
      }
    end)

    ticket =
      ticketv2(
        chain_id: @base_id,
        server_id: Wallet.address!(Diode.wallet()),
        fleet_contract: fleet,
        total_connections: 1,
        total_bytes: 4096,
        local_address: "fleet_validation_test",
        epoch: 1,
        device_signature: <<0::520>>
      )

    assert :ok = FleetValidation.ensure_valid(ticket)

    row = Model.FleetSql.get(@base_id, fleet)
    assert row.registry_exists == 1
    assert row.stake == large_stake
    assert row.registry_checked_at > 0
  end

  test "ensure_valid rejects Base fleet when GetFleet returns integer exists 0" do
    fleet = Chains.Base.developer_fleet_address()
    now = System.os_time(:second)

    Model.FleetSql.upsert(%{
      chain_id: @base_id,
      fleet: fleet,
      is_contract: 1,
      registry_exists: 0,
      stake: 0,
      contract_checked_at: now,
      registry_checked_at: 0,
      stake_checked_at: 0
    })

    Application.put_env(:diode, :fleet_validation_registry_fn, fn _chain_id, _fleet ->
      %{
        exists: 0,
        currentBalance: 0,
        withdrawRequestSize: 0,
        withdrawableBalance: 0,
        currentEpoch: 0,
        score: 0
      }
    end)

    ticket =
      ticketv2(
        chain_id: @base_id,
        server_id: Wallet.address!(Diode.wallet()),
        fleet_contract: fleet,
        total_connections: 1,
        total_bytes: 4096,
        local_address: "fleet_validation_test",
        epoch: 1,
        device_signature: <<0::520>>
      )

    assert :ok = FleetValidation.ensure_valid(ticket)

    row = Model.FleetSql.get(@base_id, fleet)
    assert row.registry_exists == 0
  end

  test "ensure_valid skips all RPCs and returns :ok for frozen Moonbeam chain" do
    fleet = Chains.Moonbeam.developer_fleet_address()

    Application.put_env(:diode, :fleet_validation_contract_fn, fn _chain_id, _fleet ->
      flunk("contract RPC must not be called for frozen Moonbeam chain")
    end)

    Application.put_env(:diode, :fleet_validation_registry_fn, fn _chain_id, _fleet ->
      flunk("registry RPC must not be called for frozen Moonbeam chain")
    end)

    ticket =
      ticketv2(
        chain_id: @moonbeam_id,
        server_id: Wallet.address!(Diode.wallet()),
        fleet_contract: fleet,
        total_connections: 1,
        total_bytes: 4096,
        local_address: "fleet_validation_test",
        epoch: 689,
        device_signature: <<0::520>>
      )

    assert :ok = FleetValidation.ensure_valid(ticket)
    assert Model.FleetSql.get(@moonbeam_id, fleet) == nil
  end

  test "ensure_valid returns :ok without persisting invalid row when get_code RPC fails" do
    fleet = Chains.Base.developer_fleet_address()

    Application.put_env(:diode, :fleet_validation_contract_fn, fn _chain_id, _fleet ->
      raise "RPC error in Chains.Base.eth_getCode([\"0x\", \"latest\"]): block not found"
    end)

    ticket =
      ticketv2(
        chain_id: @base_id,
        server_id: Wallet.address!(Diode.wallet()),
        fleet_contract: fleet,
        total_connections: 1,
        total_bytes: 4096,
        local_address: "fleet_validation_test",
        epoch: 1,
        device_signature: <<0::520>>
      )

    assert :ok = FleetValidation.ensure_valid(ticket)
    assert Model.FleetSql.get(@base_id, fleet) == nil
  end

  test "ensure_valid returns :ok without overwriting FleetSql when registry RPC fails" do
    fleet = Chains.Base.developer_fleet_address()
    now = System.os_time(:second)

    Model.FleetSql.upsert(%{
      chain_id: @base_id,
      fleet: fleet,
      is_contract: 1,
      registry_exists: 0,
      stake: 0,
      contract_checked_at: now,
      registry_checked_at: 0,
      stake_checked_at: 0
    })

    Application.put_env(:diode, :fleet_validation_registry_fn, fn _chain_id, _fleet ->
      raise "RPC error in Chains.Base.eth_call(...): block not found"
    end)

    ticket =
      ticketv2(
        chain_id: @base_id,
        server_id: Wallet.address!(Diode.wallet()),
        fleet_contract: fleet,
        total_connections: 1,
        total_bytes: 4096,
        local_address: "fleet_validation_test",
        epoch: 1,
        device_signature: <<0::520>>
      )

    assert :ok = FleetValidation.ensure_valid(ticket)
    assert Model.FleetSql.get(@base_id, fleet).registry_checked_at == 0
  end

  test "ensure_valid throttles repeated invalid fleet warnings within the refresh window" do
    fleet = Chains.Base.developer_fleet_address()
    now = System.os_time(:second)
    reason = "unknown fleet"
    warn_key = {:fleet_validation_warn, @base_id, fleet, reason}
    Ets.remove(Diode, warn_key)

    on_exit(fn -> Ets.remove(Diode, warn_key) end)

    Model.FleetSql.upsert(%{
      chain_id: @base_id,
      fleet: fleet,
      is_contract: 1,
      registry_exists: 0,
      stake: 0,
      contract_checked_at: now,
      registry_checked_at: 0,
      stake_checked_at: 0
    })

    Application.put_env(:diode, :fleet_validation_registry_fn, fn _chain_id, _fleet ->
      %{
        exists: 0,
        currentBalance: 0,
        withdrawRequestSize: 0,
        withdrawableBalance: 0,
        currentEpoch: 0,
        score: 0
      }
    end)

    ticket =
      ticketv2(
        chain_id: @base_id,
        server_id: Wallet.address!(Diode.wallet()),
        fleet_contract: fleet,
        total_connections: 1,
        total_bytes: 4096,
        local_address: "fleet_validation_test",
        epoch: 1,
        device_signature: <<0::520>>
      )

    log =
      capture_log(fn ->
        assert :ok = FleetValidation.ensure_valid(ticket)
        assert :ok = FleetValidation.ensure_valid(ticket)
      end)

    matches = Regex.scan(~r/Fleet validation failed on:/, log)
    assert length(matches) == 1
  end
end
