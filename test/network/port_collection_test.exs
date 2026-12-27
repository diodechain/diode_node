# Diode Server
# Copyright 2021-2025 Diode
# Licensed under the Diode License, Version 1.1
defmodule Network.PortCollectionTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias Network.PortCollection

  test "deny_portopen on missing port returns {:ok, pc} without logging an error" do
    pc = %PortCollection{pid: self()}
    ref = <<1, 2, 3, 4>>

    error_log =
      capture_log([level: :error], fn ->
        assert {:ok, ^pc} = PortCollection.deny_portopen(pc, ref, "not found")
      end)

    assert error_log == ""
  end
end
