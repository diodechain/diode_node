# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule LocalLock do
  @moduledoc """
  Lightweight node-local per-key mutex with FIFO waiter queueing and re-entrancy.

  Replaces `:global.trans/2` for node-local single-flight operations so waiters
  block cleanly in `GenServer.call/3` instead of polling with `:global.random_sleep`.
  """
  use GenServer

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__, hibernate_after: 5_000)
  end

  @doc """
  Executes `fun` while holding the node-local lock for `key`.

  Re-entrant for the same calling process on the same key. Always releases the
  lock when `fun` returns, raises, throws, exits, or the holder process dies.
  """
  def run(key, fun) when is_function(fun, 0) do
    ensure_started()
    :ok = GenServer.call(__MODULE__, {:acquire, key}, :infinity)

    try do
      fun.()
    after
      GenServer.call(__MODULE__, {:release, key}, :infinity)
    end
  end

  @doc false
  def ensure_started(supervisor_pid \\ Process.whereis(Diode.Supervisor)) do
    case Process.whereis(__MODULE__) do
      nil ->
        if is_pid(supervisor_pid) and supervised_by?(supervisor_pid) do
          wait_for_supervised(20)
        else
          case GenServer.start(__MODULE__, [], name: __MODULE__, hibernate_after: 5_000) do
            {:ok, _pid} -> :ok
            {:error, {:already_started, _pid}} -> :ok
          end
        end

      _pid ->
        :ok
    end
  end

  defp supervised_by?(sup) do
    sup
    |> Supervisor.which_children()
    |> Enum.any?(&match?({LocalLock, _, _, _}, &1))
  catch
    :exit, _ -> false
  end

  defp wait_for_supervised(0), do: :ok

  defp wait_for_supervised(retries) do
    case Process.whereis(__MODULE__) do
      nil ->
        Process.sleep(10)
        wait_for_supervised(retries - 1)

      _pid ->
        :ok
    end
  end

  @impl GenServer
  def init([]) do
    {:ok, %{locks: %{}, monitors: %{}}}
  end

  @impl GenServer
  def handle_call({:acquire, key}, {pid, _tag} = from, state) do
    case Map.get(state.locks, key) do
      nil ->
        ref = Process.monitor(pid)

        state = %{
          state
          | locks: Map.put(state.locks, key, {pid, ref, 1, :queue.new()}),
            monitors: Map.put(state.monitors, ref, key)
        }

        {:reply, :ok, state}

      {^pid, ref, count, waiters} ->
        locks = Map.put(state.locks, key, {pid, ref, count + 1, waiters})
        {:reply, :ok, %{state | locks: locks}}

      {holder_pid, ref, count, waiters} ->
        locks = Map.put(state.locks, key, {holder_pid, ref, count, :queue.in(from, waiters)})
        {:noreply, %{state | locks: locks}}
    end
  end

  def handle_call({:release, key}, {pid, _tag}, state) do
    case Map.get(state.locks, key) do
      {^pid, ref, count, waiters} when count > 1 ->
        locks = Map.put(state.locks, key, {pid, ref, count - 1, waiters})
        {:reply, :ok, %{state | locks: locks}}

      {^pid, ref, 1, waiters} ->
        Process.demonitor(ref, [:flush])
        state = %{state | monitors: Map.delete(state.monitors, ref)}
        {:reply, :ok, grant_next(key, waiters, state)}

      _other ->
        {:reply, :ok, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        {:noreply, state}

      {key, monitors} ->
        state = %{state | monitors: monitors}

        case Map.get(state.locks, key) do
          {^pid, ^ref, _count, waiters} ->
            {:noreply, grant_next(key, waiters, state)}

          _other ->
            {:noreply, state}
        end
    end
  end

  defp grant_next(key, waiters, state) do
    case :queue.out(waiters) do
      {:empty, _} ->
        %{state | locks: Map.delete(state.locks, key)}

      {{:value, {waiter_pid, _tag} = from}, rest} ->
        if Process.alive?(waiter_pid) do
          ref = Process.monitor(waiter_pid)
          GenServer.reply(from, :ok)

          %{
            state
            | locks: Map.put(state.locks, key, {waiter_pid, ref, 1, rest}),
              monitors: Map.put(state.monitors, ref, key)
          }
        else
          grant_next(key, rest, state)
        end
    end
  end
end
