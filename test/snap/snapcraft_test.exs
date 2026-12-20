# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1

# Snap Store USN scans (e.g. USN-8737-2) are resolved by rebuilding when
# libc6 is staged from the Ubuntu archive without a version pin.
defmodule Snap.SnapcraftTest do
  use ExUnit.Case, async: true

  @snapcraft Path.expand("../../snap/snapcraft.yaml", __DIR__)

  setup_all do
    {:ok, yaml: File.read!(@snapcraft)}
  end

  test "uses core24 so staged debs come from Ubuntu 24.04 (noble)", %{yaml: yaml} do
    assert yaml =~ ~r/^base:\s*core24\s*$/m
  end

  test "does not pin apt sources that would freeze libc6 away from USNs", %{yaml: yaml} do
    refute yaml =~ ~r/^package-repositories:/m
  end

  test "libc6 is listed unpinned in build-packages and stage-packages", %{yaml: yaml} do
    for section <- ["build-packages", "stage-packages"] do
      packages = listed_packages(yaml, section)
      libc6 = Enum.filter(packages, &String.starts_with?(&1, "libc6"))

      assert libc6 == ["libc6"],
             "#{section} must list unpinned libc6 so a snap rebuild pulls archive security updates (USN-8737-2); got: #{inspect(libc6)}"
    end
  end

  test "rsync is listed in build-packages for filtered override-pull sync", %{yaml: yaml} do
    assert "rsync" in listed_packages(yaml, "build-packages")
  end

  test "override-pull syncs sources with rsync excluding host _build, deps, and snapcraft work dirs",
       %{yaml: yaml} do
    override_pull = block_scalar(yaml, "override-pull")

    refute override_pull =~ ~r/^\s*craftctl\s+default\b/m
    assert override_pull =~ ~r/\brsync\b/
    assert override_pull =~ "--delete"
    assert override_pull =~ "--delete-excluded"
    assert override_pull =~ ~s("$CRAFT_PROJECT_DIR/")
    assert override_pull =~ ~s("$CRAFT_PART_SRC/")

    for pattern <- [
          "/_build",
          "/deps",
          "/vendor/*/_build",
          "/vendor/*/deps",
          "/parts",
          "/stage",
          "/prime",
          "/overlay",
          "/.craft"
        ] do
      assert override_pull =~ "--exclude='#{pattern}'",
             "override-pull must exclude #{pattern}"
    end
  end

  defp block_scalar(yaml, key) do
    lines = String.split(yaml, "\n")

    start =
      Enum.find_index(lines, fn line ->
        String.match?(line, ~r/^(\s+)#{Regex.escape(key)}:\s*\|\s*$/)
      end)

    assert is_integer(start), "missing #{key} block in snap/snapcraft.yaml"

    [_, key_indent] = Regex.run(~r/^(\s+)#{Regex.escape(key)}:/, Enum.at(lines, start))
    key_indent_len = String.length(key_indent)

    lines
    |> Enum.drop(start + 1)
    |> Enum.take_while(fn line ->
      line == "" or
        String.length(line) - String.length(String.trim_leading(line)) > key_indent_len
    end)
    |> Enum.join("\n")
  end

  defp listed_packages(yaml, section) do
    lines = String.split(yaml, "\n")

    start =
      Enum.find_index(lines, fn line ->
        String.match?(line, ~r/^\s{2,4}#{Regex.escape(section)}:\s*$/)
      end)

    assert is_integer(start), "missing #{section} in snap/snapcraft.yaml"

    lines
    |> Enum.drop(start + 1)
    |> Enum.take_while(&list_continuation?/1)
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/^\s+-\s+(\S+)\s*$/, line) do
        [_, pkg] -> [pkg]
        _ -> []
      end
    end)
  end

  defp list_continuation?(line) do
    String.match?(line, ~r/^\s*(?:#|$|- )/)
  end
end
