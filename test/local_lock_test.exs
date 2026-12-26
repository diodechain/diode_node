# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule LocalLockTest do
  use ExUnit.Case, async: false

  test "enforces mutual exclusion across concurrent tasks" do
    key = {:mutex, System.unique_integer([:positive])}
    active = :atomics.new(1, [])
    max_active = :atomics.new(1, [])

    tasks =
      for i <- 1..8 do
        Task.async(fn ->
          LocalLock.run(key, fn ->
            cur = :atomics.add_get(active, 1, 1)
            update_max(max_active, cur)
            Process.sleep(10)
            :atomics.sub(active, 1, 1)
            i
          end)
        end)
      end

    results = Task.await_many(tasks, 5_000)
    assert Enum.sort(results) == Enum.to_list(1..8)
    assert :atomics.get(max_active, 1) == 1
  end

  test "automatically unlocks when holder crashes or raises" do
    key = {:crash, System.unique_integer([:positive])}
    parent = self()

    # Case 1: holder raises an exception
    assert_raise RuntimeError, "boom", fn ->
      LocalLock.run(key, fn -> raise "boom" end)
    end

    assert LocalLock.run(key, fn -> :recovered_after_raise end) == :recovered_after_raise

    # Case 2: holder is killed while another waiter is blocked
    holder =
      spawn(fn ->
        LocalLock.run(key, fn ->
          send(parent, {:locked, self()})

          receive do
            :never -> :ok
          end
        end)
      end)

    assert_receive {:locked, ^holder}, 1_000

    waiter =
      Task.async(fn ->
        LocalLock.run(key, fn -> :acquired_after_kill end)
      end)

    Process.sleep(20)
    Process.exit(holder, :kill)

    assert Task.await(waiter, 2_000) == :acquired_after_kill
  end

  test "supports re-entrancy without self-deadlock" do
    key = {:reentrant, System.unique_integer([:positive])}
    parent = self()

    result =
      LocalLock.run(key, fn ->
        inner =
          LocalLock.run(key, fn ->
            :nested_ok
          end)

        # Lock must still be held after the inner call returns
        contender =
          Task.async(fn ->
            send(parent, :contender_waiting)
            LocalLock.run(key, fn -> :contender_done end)
          end)

        assert_receive :contender_waiting, 1_000
        refute Task.yield(contender, 50)
        {inner, contender}
      end)

    {inner, contender} = result
    assert inner == :nested_ok
    assert Task.await(contender, 2_000) == :contender_done
  end

  test "uncontended keys run concurrently" do
    id = System.unique_integer([:positive])
    parent = self()

    task_a =
      Task.async(fn ->
        LocalLock.run({:key_a, id}, fn ->
          send(parent, {:entered, :a, self()})

          receive do
            :proceed -> :a_done
          end
        end)
      end)

    task_b =
      Task.async(fn ->
        LocalLock.run({:key_b, id}, fn ->
          send(parent, {:entered, :b, self()})

          receive do
            :proceed -> :b_done
          end
        end)
      end)

    assert_receive {:entered, :a, pid_a}, 1_000
    assert_receive {:entered, :b, pid_b}, 1_000

    send(pid_a, :proceed)
    send(pid_b, :proceed)

    assert Task.await(task_a, 2_000) == :a_done
    assert Task.await(task_b, 2_000) == :b_done
  end

  test "ensure_started only waits when supervisor actually manages LocalLock" do
    if pid = Process.whereis(LocalLock) do
      # Only stop LocalLock in isolated --no-start tests where no supervisor owns it
      if is_nil(Process.whereis(Diode.Supervisor)) do
        GenServer.stop(pid, :normal)
      end
    end

    if is_nil(Process.whereis(LocalLock)) do
      # Case 1: supervisor actually has a LocalLock child -> do not spawn unsupervised
      stub_child = %{
        id: LocalLock,
        start: {Task, :start_link, [fn -> Process.sleep(:infinity) end]}
      }

      {:ok, managing_sup} = Supervisor.start_link([stub_child], strategy: :one_for_one)

      try do
        assert :ok = LocalLock.ensure_started(managing_sup)
        assert Process.whereis(LocalLock) == nil
      after
        Supervisor.stop(managing_sup, :normal)
      end

      # Case 2: empty supervisor (no_start: true) -> starts LocalLock cleanly
      {:ok, empty_sup} = Supervisor.start_link([], strategy: :one_for_one)

      try do
        assert :ok = LocalLock.ensure_started(empty_sup)
        assert is_pid(Process.whereis(LocalLock))
      after
        Supervisor.stop(empty_sup, :normal)
      end
    else
      # Under a live supervisor, ensure_started is a no-op and preserves the supervised pid
      supervised_pid = Process.whereis(LocalLock)
      assert :ok = LocalLock.ensure_started(Process.whereis(Diode.Supervisor))
      assert Process.whereis(LocalLock) == supervised_pid
    end
  end

  defp update_max(ref, val) do
    prev = :atomics.get(ref, 1)

    if val > prev do
      case :atomics.compare_exchange(ref, 1, prev, val) do
        :ok -> :ok
        _ -> update_max(ref, val)
      end
    end
  end
end
