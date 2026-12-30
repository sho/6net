defmodule Sixnet.Api.Params do
  @moduledoc """
  Reads what a tenant sent that names no record of its own. What cannot be read
  is `{:error, :invalid}`. Ids that name records are `Sixnet.Api.Lookup`'s.
  """

  @type invalid :: {:error, :invalid}

  # The first instant a `timestamp` of the database's may be.
  @earliest ~U[-4713-11-24 00:00:00.000000Z]

  @doc "A time, as RFC 3339."
  @spec time(term()) :: {:ok, DateTime.t()} | invalid()
  def time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, %DateTime{microsecond: {microsecond, _digits}} = at, _offset} ->
        {:ok, %{at | microsecond: {microsecond, 6}}}

      {:error, _reason} ->
        {:error, :invalid}
    end
  end

  def time(_other), do: {:error, :invalid}

  @doc "`time/1`, for one the database is asked about: a time it can take."
  @spec queried_time(term()) :: {:ok, DateTime.t()} | invalid()
  def queried_time(at) do
    with {:ok, at} <- time(at),
         do: if(DateTime.before?(at, @earliest), do: {:error, :invalid}, else: {:ok, at})
  end

  @doc """
  `queried_time/1`, for one that is stored. An event has it in writing, so its
  year in UTC has four digits: an offset can take it past 9999.
  """
  @spec stored_time(term()) :: {:ok, DateTime.t()} | invalid()
  def stored_time(at) do
    with {:ok, at} <- queried_time(at),
         do: if(at.year > 9999, do: {:error, :invalid}, else: {:ok, at})
  end

  @doc """
  An id of the client's own, which is kept and not looked up. Written as a UUID
  is: `Ecto.UUID.cast/1` would also take any sixteen bytes for one.
  """
  @spec uuid(term()) :: {:ok, Ecto.UUID.t()} | invalid()
  def uuid(id) when is_binary(id) and byte_size(id) == 36 do
    with :error <- Ecto.UUID.cast(id), do: {:error, :invalid}
  end

  def uuid(_other), do: {:error, :invalid}

  @doc "An IPv6 address, which is all an overlay address is ever written as."
  @spec ipv6(term()) :: {:ok, String.t()} | invalid()
  def ipv6(address) when is_binary(address) do
    case address |> String.to_charlist() |> :inet.parse_ipv6strict_address() do
      {:ok, _parsed} -> {:ok, address}
      {:error, :einval} -> {:error, :invalid}
    end
  end

  def ipv6(_other), do: {:error, :invalid}

  @doc "`true`, or `false` where it is absent."
  @spec flag(term()) :: {:ok, boolean()} | invalid()
  def flag(nil), do: {:ok, false}
  def flag(flag) when is_boolean(flag), do: {:ok, flag}
  def flag(_other), do: {:error, :invalid}

  @doc "Why, in the client's words, or `default`."
  @spec reason(map(), String.t()) :: String.t()
  def reason(%{"reason" => reason}, _default) when is_binary(reason) and reason != "",
    do: String.slice(reason, 0, 500)

  def reason(_attrs, default), do: default
end
