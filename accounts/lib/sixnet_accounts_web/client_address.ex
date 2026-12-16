defmodule SixnetAccountsWeb.ClientAddress do
  @moduledoc """
  Who is calling, as limits count them: an IPv4 address, or the `/64` of an
  IPv6 one, since one subscriber has all of a `/64` to call from.

  `X-Forwarded-For` is believed only from a proxy named in `TRUSTED_PROXY`,
  and then only its last address that is not such a proxy. What stands before
  that was written by the caller.
  """

  import Bitwise

  @doc "Raises if `TRUSTED_PROXY` cannot be read, so that it stops a start and not a sign-in."
  @spec check!() :: :ok
  def check! do
    _ranges = trusted()
    :ok
  end

  @doc "The caller, as a string."
  @spec caller(Plug.Conn.t()) :: String.t()
  def caller(conn) do
    trusted = trusted()

    conn
    |> Plug.Conn.get_req_header("x-forwarded-for")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.reverse()
    |> Enum.reduce_while(unmap(conn.remote_ip), fn forwarded, nearest ->
      with true <- trusted?(nearest, trusted),
           {:ok, address} <- forwarded |> String.trim() |> String.to_charlist() |> parse() do
        {:cont, address}
      else
        _not_believed -> {:halt, nearest}
      end
    end)
    |> name()
  end

  defp name({_, _, _, _} = address), do: to_string(:inet.ntoa(address))

  defp name({a, b, c, d, _, _, _, _}),
    do: to_string(:inet.ntoa({a, b, c, d, 0, 0, 0, 0})) <> "/64"

  defp parse(text) do
    with {:ok, address} <- :inet.parse_strict_address(text), do: {:ok, unmap(address)}
  end

  # The service listens on IPv6, where an IPv4 caller is `::ffff:a.b.c.d`. Left
  # like that, every one of them would share a `/64`.
  defp unmap({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: {high >>> 8, high &&& 0xFF, low >>> 8, low &&& 0xFF}

  defp unmap(address), do: address

  defp trusted do
    :sixnet_accounts
    |> Application.fetch_env!(__MODULE__)
    |> Keyword.fetch!(:trusted_proxies)
    |> String.split(",", trim: true)
    |> Enum.map(&range/1)
  end

  defp range(text) do
    with [address | bits] when length(bits) <= 1 <- text |> String.trim() |> String.split("/"),
         {:ok, address} <- address |> String.to_charlist() |> :inet.parse_strict_address(),
         {:ok, bits} <- bits(bits, size(address)) do
      {address, bits}
    else
      _malformed -> raise ArgumentError, "TRUSTED_PROXY: #{inspect(text)} is no address or range"
    end
  end

  defp bits([], size), do: {:ok, size}

  defp bits([text], size) do
    case Integer.parse(text) do
      {bits, ""} when bits in 0..size//1 -> {:ok, bits}
      _other -> :error
    end
  end

  defp trusted?(address, ranges) do
    Enum.any?(ranges, fn {network, bits} ->
      size(address) == size(network) and
        number(address) >>> (size(address) - bits) == number(network) >>> (size(network) - bits)
    end)
  end

  defp size(address) when tuple_size(address) == 4, do: 32
  defp size(address) when tuple_size(address) == 8, do: 128

  defp number(address) do
    part = if tuple_size(address) == 4, do: 8, else: 16
    address |> Tuple.to_list() |> Enum.reduce(0, &((&2 <<< part) + &1))
  end
end
