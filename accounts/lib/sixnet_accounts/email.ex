defmodule SixnetAccounts.Email do
  @moduledoc """
  What counts as one email address.

  `canonical/1` is the only definition, used wherever an address is compared,
  stored or written to. Mail always goes to the canonical form, so the mailbox
  that receives a sign-in link is the one that names the account.

  The part before the `@` is lowercased too. The standard lets a mail host
  treat `Bob@` and `bob@` as two mailboxes; almost none do, and people type
  both. Dots and `+tags` are kept, so `a.b@` and `ab@` are different.
  """

  @max_bytes 254
  @max_local_bytes 64

  # Letters and digits of any script, and the marks an address may hold
  # unquoted. Nothing that separates addresses or ends a header line.
  @local ~r/\A[\p{L}\p{M}\p{N}!#$%&'*+\/=?^_`{|}~.-]+\z/u
  @domain ~r/\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+(?:[a-z][a-z0-9-]{0,61}[a-z0-9])\z/

  @doc "The canonical form of an address, or `:error` when it is not one address."
  @spec canonical(term()) :: {:ok, String.t()} | :error
  def canonical(address) when is_binary(address) and byte_size(address) <= 1_000 do
    with true <- String.valid?(address),
         [local, domain] <- address |> String.trim() |> fold() |> String.split("@"),
         true <- byte_size(local) <= @max_local_bytes and local =~ @local,
         {:ok, domain} <- ascii(domain),
         true <- domain =~ @domain,
         canonical = local <> "@" <> domain,
         true <- byte_size(canonical) <= @max_bytes do
      {:ok, canonical}
    else
      _not_an_address -> :error
    end
  end

  def canonical(_other), do: :error

  @doc "The part before the `@`, which is the first name an account is given."
  @spec local_part(String.t()) :: String.t()
  def local_part(canonical), do: canonical |> String.split("@") |> hd()

  # Composed again after lowercasing, which can take a letter apart.
  defp fold(text) do
    text |> String.normalize(:nfc) |> String.downcase() |> String.normalize(:nfc)
  end

  # `:idna` exits on a name it cannot encode.
  defp ascii(domain) do
    {:ok,
     domain
     |> String.to_charlist()
     |> :idna.encode([:uts46, :std3_rules])
     |> List.to_string()
     |> String.downcase()}
  catch
    _kind, _reason -> :error
  end
end
