defmodule SixnetAccounts.SecretToken do
  @moduledoc """
  The tokens this service gives out: 32 random bytes, sent once as text and
  stored only as a SHA-256 hash.
  """

  @bytes 32

  @doc "A new token, as the text to give out and the hash to store."
  @spec new() :: {text :: String.t(), hash :: binary()}
  def new do
    bytes = :crypto.strong_rand_bytes(@bytes)
    {Base.url_encode64(bytes, padding: false), hash(bytes)}
  end

  @doc "The hash a token is stored under, or `:error` when it cannot be one of ours."
  @spec hash_of(term()) :: {:ok, binary()} | :error
  def hash_of(text) when is_binary(text) do
    case Base.url_decode64(text, padding: false) do
      {:ok, <<bytes::binary-size(@bytes)>>} -> {:ok, hash(bytes)}
      _other -> :error
    end
  end

  def hash_of(_other), do: :error

  defp hash(bytes), do: :crypto.hash(:sha256, bytes)
end
