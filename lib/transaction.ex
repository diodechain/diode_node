defmodule Diode.Transaction do
  def execute(tx) do
    chain_id = tx.chain_id

    case Shell.call_tx!(tx, "latest") do
      "0x" <> _ ->
        nonce = RemoteChain.NonceProvider.nonce(chain_id)

        tx =
          if tx.nonce != nonce do
            %{tx | nonce: nonce}
            |> DiodeClient.Transaction.sign(DiodeClient.Wallet.privkey!(Diode.wallet()))
          else
            tx
          end

        txhash = Shell.submit_tx(tx)

        if is_binary(txhash) do
          RemoteChain.NonceProvider.confirm_nonce(chain_id, nonce)
          {:ok, txhash}
        else
          RemoteChain.NonceProvider.cancel_nonce(chain_id, nonce)
          {:error, txhash}
        end

      {{:evmc_revert, reason}, _} ->
        {:error, "EVM error: #{inspect(reason)}"}

      other ->
        {:error, "Unknown error: #{inspect(other)}"}
    end
  end
end
