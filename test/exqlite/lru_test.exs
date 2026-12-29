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

  test "delete/2 removes an existing key", %{name: name} do
    key = {Chains.Diode, "eth_getBlockByNumber", ["0xb7cfa0", false]}
    value = %{"result" => %{"hash" => "0x00001196cf"}}

    Exqlite.LRU.set(name, key, value)
    assert Exqlite.LRU.get(name, key) == value

    Exqlite.LRU.delete(name, key)
    assert Exqlite.LRU.get(name, key) == nil
  end
end
