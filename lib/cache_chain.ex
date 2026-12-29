defmodule CacheChain do
  defstruct [:a, :b]

  def new(a, b) do
    %__MODULE__{a: a, b: b}
  end

  def put(%CacheChain{} = cache, key, value) do
    LocalLock.run({__MODULE__, key}, fn ->
      a = RemoteChain.Cache.put(cache.a, key, value)
      b = invalidate_backing(cache.b, key, value)
      %CacheChain{cache | a: a, b: b}
    end)
  end

  @doc """
  Writes `value` to the primary tier synchronously and invalidates any stale
  backing-tier entry in a background process so GenServer hot paths never
  block on SQLite I/O.
  """
  def put_async_invalidate(%CacheChain{} = cache, key, value) do
    a = RemoteChain.Cache.put(cache.a, key, value)

    CacheChain.Invalidator.enqueue({:put, key}, fn ->
      LocalLock.run({__MODULE__, key}, fn ->
        case RemoteChain.Cache.get(cache.a, key) do
          nil -> invalidate_backing(cache.b, key, value)
          ^value -> invalidate_backing(cache.b, key, value)
          _other -> :ok
        end
      end)
    end)

    %CacheChain{cache | a: a}
  end

  def put_async_invalidate(cache, key, value), do: RemoteChain.Cache.put(cache, key, value)

  defp invalidate_backing(%Exqlite.LRU{} = b, key, value) do
    Exqlite.LRU.delete_if_different(key, value)
    b
  end

  defp invalidate_backing(b, key, value) do
    case RemoteChain.Cache.get(b, key) do
      existing when existing != nil and existing != value ->
        RemoteChain.Cache.delete(b, key)

      _ ->
        b
    end
  end

  def peek(%CacheChain{} = cache, key) do
    case RemoteChain.Cache.get(cache.a, key) do
      nil -> RemoteChain.Cache.get(cache.b, key)
      value -> value
    end
  end

  def get(%CacheChain{} = cache, key) do
    LocalLock.run({__MODULE__, key}, fn ->
      case RemoteChain.Cache.get(cache.a, key) do
        nil ->
          value = RemoteChain.Cache.get(cache.b, key)

          if value != nil do
            case cache.a do
              %BinaryLRU.Handle{} -> BinaryLRU.put_if_absent(cache.a, key, value)
              other -> RemoteChain.Cache.put(other, key, value)
            end
          end

          value

        value ->
          # We only put something into the second cache if it's queried a second time
          RemoteChain.Cache.put(cache.b, key, value)
          value
      end
    end)
  end

  def delete(%CacheChain{} = cache, key) do
    LocalLock.run({__MODULE__, key}, fn ->
      %CacheChain{
        cache
        | a: RemoteChain.Cache.delete(cache.a, key),
          b: RemoteChain.Cache.delete(cache.b, key)
      }
    end)
  end
end

defmodule CacheChain.Invalidator do
  @moduledoc false
  use GenServer

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__, hibernate_after: 5_000)
  end

  def enqueue(job_key, fun) when is_function(fun, 0) do
    ensure_started()
    GenServer.cast(__MODULE__, {:enqueue, job_key, fun})
  end

  defp ensure_started do
    case Process.whereis(__MODULE__) do
      nil ->
        case GenServer.start(__MODULE__, [], name: __MODULE__, hibernate_after: 5_000) do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
        end

      _pid ->
        :ok
    end
  end

  @impl GenServer
  def init([]) do
    {:ok, %{pending: %{}, scheduled?: false}}
  end

  @impl GenServer
  def handle_cast({:enqueue, job_key, fun}, state) do
    pending = Map.put(state.pending, job_key, fun)

    scheduled? =
      if state.scheduled? do
        true
      else
        send(self(), :drain)
        true
      end

    {:noreply, %{state | pending: pending, scheduled?: scheduled?}}
  end

  @impl GenServer
  def handle_info(:drain, state) do
    case Enum.take(state.pending, 1) do
      [{job_key, fun}] ->
        pending = Map.delete(state.pending, job_key)
        run_safely(fun)

        scheduled? =
          if map_size(pending) > 0 do
            send(self(), :drain)
            true
          else
            false
          end

        {:noreply, %{state | pending: pending, scheduled?: scheduled?}}

      [] ->
        {:noreply, %{state | scheduled?: false}}
    end
  end

  defp run_safely(fun) do
    fun.()
  rescue
    ArgumentError -> :ok
  catch
    :exit, {:noproc, _} -> :ok
    :exit, {:normal, _} -> :ok
    :exit, {:shutdown, _} -> :ok
    :exit, {{:shutdown, _}, _} -> :ok
  end
end
