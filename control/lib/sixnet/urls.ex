defmodule Sixnet.Urls do
  @moduledoc """
  The addresses this service tells nodes about.

  Both are settings an operator supplies: `config :sixnet, :base_url` is where
  this service is served, and `config :sixnet, :login_origin` is where a
  node's client signs in.
  """

  @doc "Where this service is served, with no trailing slash."
  @spec base_url() :: String.t()
  def base_url, do: Application.get_env(:sixnet, :base_url) || "http://localhost:4000"

  @doc """
  The origin a node's client signs in at: scheme, host and port, nothing else.

  Must be https, or http on a loopback host.
  """
  @spec login_origin() ::
          {:ok, String.t()} | {:error, :missing_login_origin | :invalid_login_origin}
  def login_origin do
    case Application.get_env(:sixnet, :login_origin) do
      nil -> {:error, :missing_login_origin}
      value -> normalize_login_origin(value)
    end
  end

  @doc false
  def normalize_login_origin(value) when is_binary(value) do
    trimmed = String.trim(value)

    with {:ok, uri} <- URI.new(trimmed),
         [_, authority] <- Regex.run(~r/\A[^:]+:\/\/([^\/?#]*)/, trimmed),
         true <- is_binary(uri.host) and uri.host != "",
         true <- uri.scheme == "https" or (uri.scheme == "http" and loopback?(uri.host)) do
      # The authority keeps an explicit default port, which URI.to_string/1 drops.
      authority = authority |> String.split("@") |> List.last()
      {:ok, uri.scheme <> "://" <> authority}
    else
      _ -> {:error, :invalid_login_origin}
    end
  end

  defp loopback?(host),
    do: host in ["localhost", "127.0.0.1", "::1"] or String.ends_with?(host, ".localhost")
end
