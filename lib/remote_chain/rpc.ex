# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule RemoteChain.RPC do
  alias DiodeClient.Base16

  def get_proof(chain, address, keys, block \\ "latest") do
    # requires https://eips.ethereum.org/EIPS/eip-1186
    rpc!(chain, "eth_getProof", [address, keys, encode_block(block)])
  end

  def block_number(chain) do
    rpc!(chain, "eth_blockNumber")
  end

  def get_block_by_number(chain, block \\ "latest", with_transactions \\ false) do
    rpc!(chain, "eth_getBlockByNumber", [encode_block(block), with_transactions])
  end

  def get_storage_at(chain, address, slot, block \\ "latest") do
    rpc!(chain, "eth_getStorageAt", [address, slot, encode_block(block)])
  end

  def get_code(chain, address, block \\ "latest") do
    rpc!(chain, "eth_getCode", [address, encode_block(block)])
  end

  @doc """
  Pipeline multiple `eth_getCode` calls over the NodeProxy WS connection.
  Returns codes in the same order as `addresses`.
  """
  def get_code_many(chain, addresses, block \\ "latest") when is_list(addresses) do
    if addresses == [] do
      []
    else
      block = encode_block(block)
      calls = Enum.map(addresses, fn address -> {:rpc, "eth_getCode", [address, block]} end)

      RemoteChain.Util.batch_call(RemoteChain.NodeProxy.name(chain), calls, 25_000)
      |> Enum.map(fn
        {:reply, %{"result" => result}} ->
          result

        {:reply, %{"error" => error}} ->
          raise "RPC error in get_code_many: #{inspect(error)}"

        {:reply, {:error, reason}} ->
          raise "RPC error in get_code_many: #{inspect(reason)}"

        {:error, reason} ->
          raise "Batch error in get_code_many: #{inspect(reason)}"

        :timeout ->
          raise "Timeout error in get_code_many"
      end)
    end
  end

  def get_transaction_count(chain, address, block \\ "latest") do
    rpc!(chain, "eth_getTransactionCount", [address, encode_block(block)])
  end

  def get_transaction_by_hash(chain, hash) do
    rpc!(chain, "eth_getTransactionByHash", [hash])
  end

  def get_balance(chain, address, block \\ "latest") do
    rpc!(chain, "eth_getBalance", [address, encode_block(block)])
  end

  def gas_price(chain) do
    rpc!(chain, "eth_gasPrice", [])
  end

  def send_raw_transaction(chain, tx) do
    if RemoteChain.accepts_transactions?(chain) do
      case rpc(chain, "eth_sendRawTransaction", [tx]) do
        {:ok, tx_hash} -> tx_hash
        {:error, %{"code" => -32603, "message" => "already known"}} -> :already_known
        {:error, error} -> {:error, error}
      end
    else
      {:error, :transaction_rejected}
    end
  end

  def rpc!(chain, method, params \\ []) do
    case rpc(chain, method, params) do
      {:ok, result} -> result
      {:error, error} -> raise "RPC error: #{inspect(error)}"
    end
  end

  def rpc(chain, method, params) do
    rpc_with_retry(chain, method, params, 2)
  end

  @doc false
  # Some providers (Hardhat/Ganache-style, and occasional public RPC quirks)
  # flatten error fields onto the JSON-RPC envelope instead of nesting under
  # `"error"`. Treat those as errors so callers get `{:error, _}` instead of a
  # CaseClauseError.
  def decode_rpc_response(%{"result" => result}), do: {:ok, result}
  def decode_rpc_response(%{"error" => error}), do: {:error, error}

  def decode_rpc_response(%{"code" => _code, "message" => _message} = error),
    do: {:error, error}

  def decode_rpc_response({:error, _} = err), do: err
  def decode_rpc_response(other), do: {:error, other}

  defp rpc_with_retry(chain, method, params, retries_left) do
    case decode_rpc_response(RemoteChain.NodeProxy.rpc(chain, method, params)) do
      {:ok, result} ->
        {:ok, result}

      {:error, :disconnect} when retries_left > 0 ->
        # Back off harder while WS pool is reconnecting (especially under 429).
        Process.sleep(min(5_000, 200 * (3 - retries_left + 1)))
        rpc_with_retry(chain, method, params, retries_left - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  # Ethereum JSON-RPC QUANTITY values must be lowercase hex with no leading zeros
  # (except "0x0"). Strict RPC nodes (including Base) reject values like
  # "0x0482d87d" with -32602 invalid params.
  def encode_quantity(value) when is_integer(value) and value >= 0 do
    Base16.encode(value, short: true)
  end

  def encode_quantity(<<prefix::binary-size(2), hex::binary>> = value)
      when prefix in ["0x", "0X"] do
    if valid_hex?(hex) do
      case hex |> String.downcase() |> String.trim_leading("0") do
        "" -> "0x0"
        trimmed -> "0x" <> trimmed
      end
    else
      value
    end
  end

  def encode_quantity(other), do: other

  @doc false
  # Block tags ("latest", "earliest", ...), EIP-1898 maps, and 32-byte block
  # hashes pass through unchanged; integer or shorter hex block numbers are
  # canonicalized as JSON-RPC QUANTITY values.
  def encode_block(block) when is_integer(block) and block >= 0 do
    encode_quantity(block)
  end

  def encode_block(<<prefix::binary-size(2), hex::binary>> = block)
      when prefix in ["0x", "0X"] and byte_size(hex) == 64 do
    block
  end

  def encode_block(<<prefix::binary-size(2), _::binary>> = block)
      when prefix in ["0x", "0X"] do
    encode_quantity(block)
  end

  def encode_block(other), do: other

  defp valid_hex?(""), do: false

  defp valid_hex?(hex) do
    for <<byte <- hex>>, reduce: true do
      acc -> acc and (byte in ?0..?9 or byte in ?a..?f or byte in ?A..?F)
    end
  end

  @doc false
  def build_call_params(opts \\ []) do
    to = Keyword.fetch!(opts, :to)
    data = Keyword.fetch!(opts, :data)
    block = Keyword.get(opts, :block, "latest") |> encode_block()

    params =
      Enum.reduce([:gas, :gasPrice, :value], %{to: to, data: data}, fn key, params ->
        case opts[key] do
          nil -> params
          value -> Map.put(params, key, encode_quantity(value))
        end
      end)

    params =
      case opts[:from] do
        nil -> params
        "0x" <> _ = from -> Map.put(params, :from, from)
      end

    [params, block]
  end

  def call(chain, opts \\ []) do
    rpc(chain, "eth_call", build_call_params(opts))
  end

  def debug_trace_call(chain, to, from, data, block \\ "latest") do
    rpc(chain, "debug_traceCall", [%{to: to, data: data, from: from}, encode_block(block)])
  end

  def debug_trace_transaction(chain, tx_hash) do
    rpc(chain, "debug_traceTransaction", [tx_hash])
  end

  def call!(chain, opts \\ []) do
    case call(chain, opts) do
      {:ok, ret} ->
        ret

      {:error, error} ->
        raise "RPC error: #{inspect(error)} when calling #{inspect(opts)} on #{inspect(chain)}"
    end
  end

  def estimate_gas(chain, to, data, block \\ "latest") do
    rpc!(chain, "eth_estimateGas", [%{to: to, data: data}, encode_block(block)])
  end
end
