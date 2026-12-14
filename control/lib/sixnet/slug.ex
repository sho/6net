defmodule Sixnet.Slug do
  @moduledoc """
  Turns a display name into a label that is safe in a DNS name.

  Lowercase, accents folded away, whitespace to a hyphen, and everything else
  dropped: `"Q3/Q4 Report"` is `"q3q4-report"`.
  """

  @max_length 60
  @fallback "untitled"

  @doc "Slugs a name. Returns `\"untitled\"` when no character survives."
  @spec slugify(String.t()) :: String.t()
  def slugify(name) when is_binary(name) do
    name
    |> String.downcase()
    |> String.normalize(:nfd)
    |> String.replace(~r/[^a-z0-9\s-]/u, "")
    |> String.replace(~r/[\s-]+/, "-")
    |> String.trim("-")
    |> String.slice(0, @max_length)
    |> String.trim("-")
    |> case do
      "" -> @fallback
      slug -> slug
    end
  end
end
