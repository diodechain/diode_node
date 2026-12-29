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

    spawn(fn ->
      try do
        LocalLock.run({__MODULE__, key}, fn ->
          case RemoteChain.Cache.get(cache.a, key) do
            nil -> invalidate_backing(cache.b, key, value)
            ^value -> invalidate_backing(cache.b, key, value)
            _other -> :ok
          end
        end)
      catch
        :exit, {:noproc, _} -> :ok
        :exit, {:normal, _} -> :ok
        :exit, {:shutdown, _} -> :ok
      end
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
            RemoteChain.Cache.put(cache.a, key, value)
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
