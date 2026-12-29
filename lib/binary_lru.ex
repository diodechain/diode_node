defmodule BinaryLRU do
  defstruct [:max_size, :key_queue, :current_size, :ets_table, :name]
  use GenServer

  defmodule Handle do
    defstruct [:pid, :ets_table]
  end

  alias __MODULE__.Handle

  def start_link(opts \\ []) do
    max_memory_size = Keyword.fetch!(opts, :max_memory_size)
    name = Keyword.fetch!(opts, :name)
    gen_opts = [hibernate_after: 5_000, name: name]
    GenServer.start_link(__MODULE__, [max_memory_size, name], gen_opts)
  end

  def new(name, max_memory_size) do
    {:ok, pid} = start_link(name: name, max_memory_size: max_memory_size)
    handle(pid)
  end

  def handle(pid) do
    GenServerDbg.call(pid, :handle)
  end

  def memory_size(%Handle{pid: pid}) do
    GenServerDbg.call(pid, :memory_size)
  end

  def size(%Handle{pid: pid}) do
    GenServerDbg.call(pid, :size)
  end

  def insert(lru, key, value), do: put(lru, key, value)

  def put(%Handle{} = handle, key, value) when is_binary(value) do
    do_put(handle, key, <<0>> <> value)
    value
  end

  def put(%Handle{} = handle, key, value) do
    do_put(handle, key, <<1>> <> :erlang.term_to_binary(value))
    value
  end

  def put_if_absent(%Handle{} = handle, key, value) when is_binary(value) do
    do_put_if_absent(handle, key, <<0>> <> value)
    value
  end

  def put_if_absent(%Handle{} = handle, key, value) do
    do_put_if_absent(handle, key, <<1>> <> :erlang.term_to_binary(value))
    value
  end

  def delete(%Handle{pid: pid}, key) do
    GenServerDbg.call(pid, {:delete, hash_key(key)})
  end

  def fetch(%Handle{} = lru, key, fun) do
    LocalLock.run({__MODULE__, lru.ets_table, key}, fn ->
      get(lru, key) || put(lru, key, fun.())
    end)
  end

  def get(%Handle{ets_table: ets_table}, key) do
    hashed_key = hash_key(key)

    case :ets.lookup(ets_table, hashed_key) do
      [{^hashed_key, _seq, data, _accounted?}] ->
        case :zlib.unzip(data) do
          <<0, data::binary>> -> data
          <<1, data::binary>> -> :erlang.binary_to_term(data)
        end

      _ ->
        nil
    end
  end

  def flush(%Handle{pid: pid}) do
    GenServerDbg.call(pid, :reinit)
  end

  def flush(name) when is_pid(name) or is_atom(name) do
    GenServerDbg.call(name, :reinit)
  end

  @impl GenServer
  def init([max_size, name]) do
    table = :ets.new(name, [:set, :public, :named_table])

    {:ok,
     %BinaryLRU{
       max_size: max_size,
       key_queue: :queue.new(),
       current_size: 0,
       ets_table: table,
       name: name
     }}
  end

  defp reinit(%BinaryLRU{} = lru) do
    :ets.delete_all_objects(lru.ets_table)

    %BinaryLRU{
      max_size: lru.max_size,
      key_queue: :queue.new(),
      current_size: 0,
      ets_table: lru.ets_table,
      name: lru.name
    }
  end

  @impl GenServer
  def handle_call(:handle, _from, state) do
    {:reply, %Handle{pid: state.name, ets_table: state.ets_table}, state}
  end

  def handle_call(:memory_size, _from, state) do
    {:reply, state.current_size, state}
  end

  def handle_call(:size, _from, state) do
    {:reply, :ets.info(state.ets_table, :size), state}
  end

  def handle_call(:reinit, _from, state) do
    {:reply, :ok, reinit(state)}
  end

  def handle_call({:delete, hashed_key}, _from, state) do
    {:reply, :ok, do_delete(hashed_key, state)}
  end

  def handle_call(
        {:replace, hashed_key, seq, data},
        _from,
        state = %BinaryLRU{current_size: current_size, key_queue: key_queue, ets_table: ets_table}
      ) do
    case :ets.lookup(ets_table, hashed_key) do
      [{^hashed_key, _old_seq, old_data, true}] when old_data == data ->
        {:reply, :ok, state}

      [{^hashed_key, old_seq, _old_data, _accounted?}] when old_seq > seq ->
        {:reply, :ok, state}

      [{^hashed_key, _old_seq, old_data, true}] ->
        size = byte_size(data)
        :ets.insert(ets_table, {hashed_key, seq, data, true})
        current_size = current_size - byte_size(old_data) + size
        key_queue = :queue.in({hashed_key, seq, size}, key_queue)

        state =
          %BinaryLRU{state | current_size: current_size, key_queue: key_queue}
          |> reduce()

        {:reply, :ok, state}

      _missing_or_unaccounted ->
        size = byte_size(data)
        :ets.insert(ets_table, {hashed_key, seq, data, true})
        current_size = current_size + size
        key_queue = :queue.in({hashed_key, seq, size}, key_queue)

        state =
          %BinaryLRU{state | current_size: current_size, key_queue: key_queue}
          |> reduce()

        {:reply, :ok, state}
    end
  end

  @impl GenServer
  def handle_cast(
        {:put, hashed_key, seq, size},
        state = %BinaryLRU{current_size: current_size, key_queue: key_queue, ets_table: ets_table}
      ) do
    case :ets.lookup(ets_table, hashed_key) do
      [{^hashed_key, ^seq, _data, false}] ->
        :ets.update_element(ets_table, hashed_key, {4, true})
        current_size = current_size + size
        key_queue = :queue.in({hashed_key, seq, size}, key_queue)

        state =
          %BinaryLRU{state | current_size: current_size, key_queue: key_queue}
          |> reduce()

        {:noreply, state}

      _other ->
        {:noreply, state}
    end
  end

  def handle_cast({:delete, hashed_key}, state) do
    {:noreply, do_delete(hashed_key, state)}
  end

  defp do_delete(
         hashed_key,
         state = %BinaryLRU{current_size: current_size, ets_table: ets_table}
       ) do
    case :ets.lookup(ets_table, hashed_key) do
      [{^hashed_key, _seq, data, accounted?}] ->
        :ets.delete(ets_table, hashed_key)
        new_size = if accounted?, do: current_size - byte_size(data), else: current_size
        %BinaryLRU{state | current_size: new_size}

      _other ->
        state
    end
  end

  defp reduce(
         state = %BinaryLRU{
           current_size: current_size,
           key_queue: key_queue,
           max_size: max_size,
           ets_table: ets_table
         }
       )
       when current_size > max_size do
    case :queue.out(key_queue) do
      {:empty, _} ->
        %BinaryLRU{state | current_size: 0}

      {{:value, {hashed_key, seq, size}}, queue} ->
        current_size =
          case :ets.lookup(ets_table, hashed_key) do
            [{^hashed_key, ^seq, _data, true}] ->
              :ets.delete(ets_table, hashed_key)
              current_size - size

            _other ->
              current_size
          end

        %BinaryLRU{state | current_size: current_size, key_queue: queue}
        |> reduce()
    end
  end

  defp reduce(state), do: state

  defp hash_key(key), do: :crypto.hash(:sha256, :erlang.term_to_binary(key))

  defp do_put(%Handle{pid: pid, ets_table: ets_table}, key, value) do
    hashed_key = hash_key(key)
    seq = :erlang.unique_integer([:monotonic])
    data = :zlib.zip(value)

    case :ets.insert_new(ets_table, {hashed_key, seq, data, false}) do
      true ->
        GenServer.cast(pid, {:put, hashed_key, seq, byte_size(data)})

      false ->
        GenServerDbg.call(pid, {:replace, hashed_key, seq, data})
    end
  end

  defp do_put_if_absent(%Handle{pid: pid, ets_table: ets_table}, key, value) do
    hashed_key = hash_key(key)
    seq = :erlang.unique_integer([:monotonic])
    data = :zlib.zip(value)

    if :ets.insert_new(ets_table, {hashed_key, seq, data, false}) do
      GenServer.cast(pid, {:put, hashed_key, seq, byte_size(data)})
    end
  end
end
