defmodule Sixnet.Net.Policy do
  @moduledoc """
  Where a request may go: a list of URL prefixes.

  A URL is allowed when it has the same scheme, host and port as a prefix and
  its path is the prefix's path or below it. An empty list allows nothing.
  """

  defstruct allowed_urls: []

  @type t :: %__MODULE__{allowed_urls: [String.t()]}

  @spec allows?(t(), String.t()) :: boolean()
  def allows?(%__MODULE__{allowed_urls: prefixes}, url) when is_binary(url) do
    target = URI.parse(url)
    Enum.any?(prefixes, &under?(target, URI.parse(&1)))
  end

  defp under?(%URI{} = target, %URI{} = prefix) do
    is_binary(prefix.host) and target.scheme == prefix.scheme and target.host == prefix.host and
      target.port == prefix.port and path_under?(target.path || "/", prefix.path || "/")
  end

  defp path_under?(path, prefix) do
    path == prefix or String.starts_with?(path, String.trim_trailing(prefix, "/") <> "/")
  end
end
