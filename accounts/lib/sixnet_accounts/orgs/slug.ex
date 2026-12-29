defmodule SixnetAccounts.Orgs.Slug do
  @moduledoc """
  An organisation's slug: its name, made safe for a DNS name, and five random
  characters, such as `acme-k7q2x`.

  Slugs are unique across every client of the control API and fixed for good.
  The random part prevents squatting and collisions, and stops anyone testing
  for another client's names. The control API refuses a slug it does not like
  for good, so one is finished here, before anything is sent.
  """

  @suffix_length 5
  # 63 is the most a DNS label holds: the name, a hyphen and the suffix.
  @name_length 63 - 1 - @suffix_length
  @alphabet ~c"abcdefghijkmnpqrstuvwxyz23456789"
  # What the control API accepts.
  @accepted ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/
  # And what it refuses of that: a slug of the form of an id, which a device
  # reads as one. `new/1` never makes it, since an id ends in a group of
  # twelve and a slug made here in one of five.
  @id_form ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  @doc "A new slug for a name. Two calls give two slugs."
  @spec new(String.t()) :: String.t()
  def new(name) when is_binary(name) do
    slug = name_part(name) <> "-" <> suffix()
    true = valid?(slug)
    slug
  end

  @doc "Whether the control API would accept it."
  @spec valid?(String.t()) :: boolean()
  def valid?(slug), do: slug =~ @accepted and not (slug =~ @id_form)

  defp name_part(name) do
    name
    |> String.normalize(:nfd)
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9\s-]/u, "")
    |> String.replace(~r/[\s-]+/u, "-")
    |> String.trim("-")
    |> String.slice(0, @name_length)
    |> String.trim("-")
    |> case do
      "" -> "org"
      part -> part
    end
  end

  # 32 characters, so each byte picks one of them evenly.
  defp suffix do
    for <<byte <- :crypto.strong_rand_bytes(@suffix_length)>>, into: "" do
      <<Enum.at(@alphabet, rem(byte, 32))>>
    end
  end
end
