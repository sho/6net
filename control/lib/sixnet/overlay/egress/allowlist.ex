defmodule Sixnet.Overlay.Egress.Allowlist do
  @moduledoc """
  Host matching for an org's egress allowlist.

  Two forms and no third: an exact host, or `*.` plus a suffix, which matches
  exactly one extra label. `*.github.com` admits `api.github.com` and refuses
  both `github.com` and `deep.api.github.com` — the second because a wildcard
  that walks down a tree is how one compromised subdomain becomes a wildcard
  nobody meant to write, and the first because a pattern that names subdomains
  is not a statement about the apex.

  An IP literal in the list is a literal permission: design §6 refuses IP-literal
  CONNECT targets *unless allowlisted as such*, and `literal?/1` is how the
  relay's caller tells the two apart.

  ## The string matched is the string dialled

  The relay hands the *same* bytes to this matcher and to its resolver, so any
  leniency here that a resolver reads differently is a bypass, not a courtesy.
  So both the host and the pattern's non-wildcard portion must be a syntactically
  valid ASCII hostname before a match is even attempted — at most 253 bytes,
  labels of 1..63 bytes, each label `[a-z0-9-]` with no leading or trailing
  hyphen. Anything else is `false`, never a match: a leading space, an embedded
  newline, an embedded NUL (which C's `getaddrinfo` truncates at, so
  `api\\0.evil.example` would resolve as `api`), `%2e` in place of a dot, a label
  or a name over length, and every non-ASCII byte.

  Case and the root dot are spelling, not meaning, on both sides of the match, so
  `REGISTRY.NPMJS.ORG.` and `registry.npmjs.org` are one destination.
  `Sixnet.Overlay.EgressSelection` already normalises the patterns that way as
  it stores them; the host arrives here off the wire, so it is normalised here.
  Both liberties are deliberately the narrowest available:

  - **ASCII case only.** `String.downcase/1` case-folds Unicode, and folding is
    not spelling — KELVIN SIGN (`U+212A`) folds to `k`, so a Unicode-folded
    matcher would admit `\\u212Aubernetes.io` against the pattern
    `kubernetes.io` while the resolver dialled the three raw bytes. DNS
    case-insensitivity is ASCII-only (RFC 4343) and so is this.
  - **One trailing dot.** A resolver-shaped name legitimately carries the root
    dot; a name carrying two has an empty label and is not a name at all.

  Pure: no DB, no resolution, no I/O. Whether a *resolved address* is a
  legitimate destination is the relay's hygiene rule (Go, design §6), not this.
  """

  @max_name 253
  @max_label 63

  @spec permits?([String.t()], String.t()) :: boolean()
  def permits?(patterns, host) when is_list(patterns) and is_binary(host) do
    host = normalise(host)
    hostname?(host) and Enum.any?(patterns, &matches?(normalise(&1), host))
  end

  @doc """
  Whether an allowlist entry is an IP literal rather than a hostname pattern.

  Laxer than Go's `netip.ParseAddr`, which refuses the odd `inet` spellings
  (`0x7f.0.0.1`, `127.1`, `010.0.0.1`, `2130706433`). That direction is the safe
  one — this over-includes into the relay's literal-allow list and Go then
  discards what it cannot parse — but the two are pinned by shared vectors so a
  later tidy-up cannot silently flip it.
  """
  @spec literal?(String.t()) :: boolean()
  def literal?(pattern) when is_binary(pattern) do
    match?({:ok, _}, pattern |> :binary.bin_to_list() |> :inet.parse_address())
  end

  @doc """
  Normalises and validates one allowlist entry as it is stored, so a pattern
  that could never match is refused here rather than written dead.

  Applies the SAME normalisation `permits?/2` applies to a host it is
  deciding — ASCII case-fold and one trailing root dot stripped — and then
  keeps only what something downstream can act on: an exact hostname, a
  one-label wildcard whose suffix is itself a hostname, or an IP literal (which
  the relay reads from `literal_allow`, never from this matcher). A stored
  entry and the host it is matched against therefore pass through one
  normaliser, so an org cannot write a pattern in a shape the matcher then
  reads as something else.

  A bracketed IPv6 entry — `[2001:db8::1]`, the URL-authority form an org may
  paste — is unwrapped to the literal it names: `:inet.parse_address` refuses
  the brackets, so left as-is the entry is `literal?/1 == false`, matches no
  host and enters no `literal_allow`, permitting nothing while saying nothing.
  Brackets around anything that is not an IP literal are `{:error,
  :invalid_host}`, because that is a mistake, not a hostname with punctuation.

  Anything that normalises to a shape no host and no literal could match is
  `{:error, :invalid_host}`. What a *resolved address* may legitimately be — a
  private range, a metadata address — is the relay's hygiene rule (Go, design
  §6), not this.
  """
  @spec normalise_pattern(String.t()) :: {:ok, String.t()} | {:error, :invalid_host}
  def normalise_pattern(entry) when is_binary(entry) do
    case unbracket(entry) do
      {:literal, inner} ->
        normalised = normalise(inner)
        if literal?(normalised), do: {:ok, normalised}, else: {:error, :invalid_host}

      {:plain, plain} ->
        normalised = normalise(plain)
        if valid_pattern?(normalised), do: {:ok, normalised}, else: {:error, :invalid_host}
    end
  end

  # A `[...]` with nothing after the closing bracket is the URL-authority form
  # of a literal; a closing bracket with a trailing port (or no closing bracket)
  # is not a host this stores, so it stays plain and is refused by the gate.
  defp unbracket("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [inner, ""] -> {:literal, inner}
      _other -> {:plain, "[" <> rest}
    end
  end

  defp unbracket(entry), do: {:plain, entry}

  defp valid_pattern?("*." <> suffix), do: hostname?(suffix)
  defp valid_pattern?(pattern), do: hostname?(pattern) or literal?(pattern)

  # `parts: 2` splits at the FIRST dot, so `label` holds exactly one label by
  # construction and `deep.api.github.com` arrives here as `"deep"` plus
  # `"api.github.com"`, which does not match the pinned suffix. That is the
  # whole of the one-label rule — there is no depth to count and get wrong.
  #
  # The suffix is gated in its own right. An exact pattern can only match a host
  # that already passed the gate, but a wildcard's suffix is never compared
  # against a validated whole, so `*.bad_suffix.com` must refuse itself here.
  defp matches?("*." <> suffix, host) do
    case String.split(host, ".", parts: 2) do
      [_label, ^suffix] -> hostname?(suffix)
      _other -> false
    end
  end

  defp matches?(pattern, host), do: pattern == host

  defp normalise(host), do: host |> String.replace_suffix(".", "") |> ascii_downcase()

  # Byte-wise on purpose: no codepoint decoding, so invalid UTF-8 is refused by
  # the character class below rather than raising on the way in.
  defp ascii_downcase(binary), do: for(<<byte <- binary>>, into: "", do: <<lower(byte)>>)

  defp lower(byte) when byte in ?A..?Z, do: byte + 32
  defp lower(byte), do: byte

  defp hostname?(name) when byte_size(name) in 1..@max_name,
    do: name |> :binary.split(".", [:global]) |> Enum.all?(&label?/1)

  defp hostname?(_name), do: false

  defp label?(label) when byte_size(label) in 1..@max_label,
    do: not String.starts_with?(label, "-") and not String.ends_with?(label, "-") and ldh?(label)

  defp label?(_label), do: false

  defp ldh?(<<>>), do: true

  defp ldh?(<<byte, rest::binary>>) when byte in ?a..?z or byte in ?0..?9 or byte == ?-,
    do: ldh?(rest)

  defp ldh?(_bytes), do: false
end
