defmodule Sixnet.Overlay.Egress.AllowlistTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Egress.Allowlist

  # 253 bytes is the longest name there is; 254 is not a name. Both are in the
  # allowlist so the over-long one proves the gate applies to PATTERNS too — an
  # entry that is not a hostname matches nothing, including itself.
  @label String.duplicate("a", 63)
  @name_253 Enum.join([@label, @label, @label, String.duplicate("b", 61)], ".")
  @name_254 Enum.join([@label, @label, @label, String.duplicate("b", 62)], ".")

  @patterns [
    "registry.npmjs.org",
    "*.github.com",
    "203.0.113.7",
    "kubernetes.io",
    "*.bad_suffix.com",
    @name_253,
    @name_254
  ]

  describe "permits?/2" do
    for {label, host, expected} <- [
          {"an exact host", "registry.npmjs.org", true},
          {"one label under a wildcard", "api.github.com", true},
          {"an internal hyphen is a legal label", "ap-i.github.com", true},
          {"the apex is not what a wildcard said", "github.com", false},
          {"a wildcard does not walk down the tree", "deep.api.github.com", false},
          {"a suffix is not a substring", "evil-github.com", false},
          {"nor a prefix", "notgithub.com", false},
          {"ASCII case is spelling", "REGISTRY.NPMJS.ORG", true},
          {"an allowlisted IP literal", "203.0.113.7", true},
          {"an IP literal that is not allowlisted", "203.0.113.8", false},
          {"the empty host", "", false},
          # The root dot is spelling, not meaning — the same rule
          # `Overlay.EgressSelection` applies to the patterns as it stores them.
          {"one root dot on an exact host", "registry.npmjs.org.", true},
          {"one root dot under a wildcard", "api.github.com.", true},
          {"two trailing dots are an empty label", "api.github.com..", false},
          {"a leading dot is an empty label", ".github.com", false},
          {"the root alone", ".", false},
          # Everything below is a byte the resolver would read differently from a
          # lenient matcher. The relay dials the string this matched, so each one
          # has to be refused rather than trimmed, folded or ignored.
          {"a leading space", " api.github.com", false},
          {"a trailing space", "api.github.com ", false},
          {"an embedded newline", "api\n.github.com", false},
          {"an embedded NUL (getaddrinfo truncates there)", "api\0.github.com", false},
          {"invalid UTF-8", <<"api", 0xFF, ".github.com">>, false},
          {"a percent-encoded dot", "%2e.github.com", false},
          {"an underscore", "api_1.github.com", false},
          {"a leading hyphen", "-api.github.com", false},
          {"a trailing hyphen", "api-.github.com", false},
          # KELVIN SIGN and FULLWIDTH LATIN SMALL LETTER A. `String.downcase/1`
          # folds the first to `k`, which would admit this against the literal
          # pattern `kubernetes.io` while the relay dialled the raw bytes.
          {"a Unicode fold of an allowlisted host", <<0x212A::utf8>> <> "ubernetes.io", false},
          {"a fullwidth letter under a wildcard", <<0xFF41::utf8>> <> "pi.github.com", false},
          {"the literal it would have folded to", "kubernetes.io", true},
          {"a 63-byte label", @label <> ".github.com", true},
          {"a 64-byte label", String.duplicate("a", 64) <> ".github.com", false},
          {"a 253-byte name", @name_253, true},
          {"a 254-byte name, allowlisted or not", @name_254, false},
          {"a wildcard whose own suffix is not a hostname", "api.bad_suffix.com", false}
        ] do
      test "#{label} => #{expected}" do
        assert Allowlist.permits?(@patterns, unquote(host)) == unquote(expected)
      end
    end

    test "an empty allowlist permits nothing" do
      refute Allowlist.permits?([], "registry.npmjs.org")
    end

    # The Go preflight proxy (node/internal/egress/preflight.go) claims to mirror
    # this matcher exactly. The two are pinned in step by ONE shared vector file
    # both read, so a later tidy-up of either cannot drift them apart on the very
    # inputs — folds, embedded bytes, length edges — where a mismatch is a bypass.
    test "this matcher and the Go preflight agree on every shared permits vector" do
      for %{"patterns" => patterns, "host" => host, "permitted" => permitted, "note" => note} <-
            shared_cases()["permits"] do
        assert Allowlist.permits?(patterns, host) == permitted,
               "disagreement on #{inspect(host)} against #{inspect(patterns)} (#{note})"
      end
    end
  end

  describe "literal?/1" do
    # The last four are `inet` spellings Go's `netip.ParseAddr` refuses. Asserted
    # as they behave today, not as they ought to: Elixir over-including into the
    # relay's literal-allow list is the fail-safe direction, because Go then
    # discards the entries it cannot parse. Flipping this without flipping the Go
    # side is what would open a hole.
    for {pattern, expected} <- [
          {"203.0.113.7", true},
          {"2001:db8::1", true},
          {"*.github.com", false},
          {"example.com", false},
          {"[::1]", false},
          {<<0xFF>>, false},
          {"0x7f.0.0.1", true},
          {"127.1", true},
          {"010.0.0.1", true},
          {"2130706433", true}
        ] do
      test "#{inspect(pattern)} => #{expected}" do
        assert Allowlist.literal?(unquote(pattern)) == unquote(expected)
      end
    end

    # The `elixir` column of the shared file is this predicate's verdict; the `go`
    # column is netip.ParseAddr's. They diverge on the odd `inet` spellings on
    # purpose (Elixir over-includes, Go discards), and that fail-safe direction is
    # what the shared file pins so neither side flips it unnoticed.
    test "this predicate matches the Elixir column of every shared literal vector" do
      for %{"pattern" => pattern, "elixir" => expected, "note" => note} <-
            shared_cases()["literal"] do
        assert Allowlist.literal?(pattern) == expected,
               "disagreement on #{inspect(pattern)} (#{note})"
      end
    end
  end

  defp shared_cases do
    "test/fixtures/connector/allowlist_cases.json"
    |> File.read!()
    |> Jason.decode!()
  end

  describe "normalise_pattern/1" do
    for {label, entry, expected} <- [
          # Spelling folded to one answer, exactly as `permits?/2` folds a host.
          {"an exact host is kept", "registry.npmjs.org", {:ok, "registry.npmjs.org"}},
          {"ASCII case is folded", "API.Stripe.com", {:ok, "api.stripe.com"}},
          {"one root dot is stripped", "api.github.com.", {:ok, "api.github.com"}},
          {"a one-label wildcard is kept", "*.github.com", {:ok, "*.github.com"}},
          {"an IPv4 literal is kept", "203.0.113.7", {:ok, "203.0.113.7"}},
          {"an IPv6 literal is kept and hex is lowered", "2001:DB8::1", {:ok, "2001:db8::1"}},
          # The Task 2 amendment (d) case: a bracketed IPv6 is unwrapped to the
          # literal it names rather than stored as a pattern that matches nothing.
          {"a bracketed IPv6 is unwrapped", "[2001:db8::1]", {:ok, "2001:db8::1"}},
          {"a bracketed IPv6 with hex is unwrapped and lowered", "[2001:DB8::1]",
           {:ok, "2001:db8::1"}},
          # Everything a stored entry must not silently become: a pattern that
          # can never match any host and enters no `literal_allow`.
          {"the empty entry is refused", "", {:error, :invalid_host}},
          {"the root alone is refused", ".", {:error, :invalid_host}},
          {"two trailing dots are an empty label", "api.github.com..", {:error, :invalid_host}},
          {"a wildcard whose suffix is not a hostname is refused", "*.bad_suffix.com",
           {:error, :invalid_host}},
          {"an underscore is refused", "api_1.github.com", {:error, :invalid_host}},
          {"a bracketed non-literal is refused", "[not-an-ip]", {:error, :invalid_host}},
          {"a bracketed literal with a port is refused", "[2001:db8::1]:443",
           {:error, :invalid_host}},
          {"a leading space is refused", " api.github.com", {:error, :invalid_host}}
        ] do
      test "#{label}" do
        assert Allowlist.normalise_pattern(unquote(entry)) == unquote(Macro.escape(expected))
      end
    end

    test "every entry it stores is one permits?/2 can act on" do
      # The write/read contract: a stored hostname or wildcard is one the matcher
      # matches, and a stored literal is one `literal?/1` recognises for the
      # relay's literal-allow list. Nothing survives storage that both then read
      # as dead.
      {:ok, host} = Allowlist.normalise_pattern("API.GitHub.com")
      assert Allowlist.permits?([host], "api.github.com")

      {:ok, wild} = Allowlist.normalise_pattern("*.github.com")
      assert Allowlist.permits?([wild], "api.github.com")

      {:ok, literal} = Allowlist.normalise_pattern("[2001:db8::1]")
      assert Allowlist.literal?(literal)
    end
  end
end
