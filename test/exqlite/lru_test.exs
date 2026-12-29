# Diode Server
# Copyright 2021-2026 Diode
# Licensed under the Diode License, Version 1.1
defmodule Exqlite.LRUTest do
  use ExUnit.Case, async: false

  setup do
    dir = Path.join(System.tmp_dir!(), "exqlite_lru_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    db_path = Path.join(dir, "lru.sq3")
    name = :"exqlite_lru_test_#{System.unique_integer([:positive])}"

    start_supervised!({Exqlite.LRU, name: name, file_path: db_path})

    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, name: name}
  end

  test "set/3 overwrites an existing key so reorged blocks are not stuck", %{name: name} do
    key = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cf9f", false]}
    orphan = %{"result" => %{"hash" => "0x000002bf33"}}
    canonical = %{"result" => %{"hash" => "0x0000081232"}}

    assert Exqlite.LRU.set(name, key, orphan) == orphan
    assert Exqlite.LRU.get(name, key) == orphan

    assert Exqlite.LRU.set(name, key, canonical) == canonical
    assert Exqlite.LRU.get(name, key) == canonical
  end

  test "set/3 is a no-op when the stored value is unchanged", %{name: name} do
    key = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cf9f", false]}
    value = %{"result" => %{"hash" => "0x0000081232"}}

    assert Exqlite.LRU.set(name, key, value) == value
    changes_before = total_changes(name)

    assert Exqlite.LRU.set(name, key, value) == value
    assert total_changes(name) == changes_before
    assert Exqlite.LRU.get(name, key) == value

    updated = %{"result" => %{"hash" => "0x0000126737"}}
    assert Exqlite.LRU.set(name, key, updated) == updated
    assert total_changes(name) == changes_before + 1
    assert Exqlite.LRU.get(name, key) == updated
  end

  test "delete/2 removes an existing key", %{name: name} do
    key = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa0", false]}
    value = %{"result" => %{"hash" => "0x00001196cf"}}

    Exqlite.LRU.set(name, key, value)
    assert Exqlite.LRU.get(name, key) == value

    Exqlite.LRU.delete(name, key)
    assert Exqlite.LRU.get(name, key) == nil
  end

  test "delete_if_different/3 deletes only mismatched entries without unnecessary writes", %{
    name: name
  } do
    key = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa1", false]}
    orphan = %{"result" => %{"hash" => "0x000002bf33"}}
    canonical = %{"result" => %{"hash" => "0x0000081232"}}

    Exqlite.LRU.set(name, key, orphan)
    changes_before = total_changes(name)

    Exqlite.LRU.delete_if_different(name, key, orphan)
    assert total_changes(name) == changes_before
    assert Exqlite.LRU.get(name, key) == orphan

    Exqlite.LRU.delete_if_different(name, key, canonical)
    assert total_changes(name) == changes_before + 1
    assert Exqlite.LRU.get(name, key) == nil
  end

  test "set/3 refreshes lastAccess when existing row is older than 3600 seconds", %{name: name} do
    key = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa2", false]}
    value = %{"result" => %{"hash" => "0x0000081232"}}

    Exqlite.LRU.set(name, key, value)
    conn = :sys.get_state(name).conn
    encoded_key = :erlang.term_to_binary(key)
    stale_ts = Exqlite.LRU.now() - 4_000

    {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "UPDATE cache SET lastAccess = ?1 WHERE key = ?2")
    :ok = Exqlite.Sqlite3.bind(stmt, [stale_ts, encoded_key])
    :done = Exqlite.Sqlite3.step(conn, stmt)
    :ok = Exqlite.Sqlite3.release(conn, stmt)

    changes_before = total_changes(name)
    Exqlite.LRU.set(name, key, value)
    assert total_changes(name) == changes_before + 1
  end

  defp total_changes(name) do
    conn = :sys.get_state(name).conn
    {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "SELECT total_changes()")
    {:row, [count]} = Exqlite.Sqlite3.step(conn, stmt)
    :done = Exqlite.Sqlite3.step(conn, stmt)
    :ok = Exqlite.Sqlite3.release(conn, stmt)
    count
  end
end
