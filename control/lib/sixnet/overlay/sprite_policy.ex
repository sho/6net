defmodule Sixnet.Overlay.SpritePolicy do
  @moduledoc """
  The deny-all-except rule set a case Sprite runs under. Whoever commissions
  the Sprite applies it; `mix overlay.sprite_policy_check` applies it to a
  throwaway one and proves what it actually enforces.

  Design §10: the relay's audit is a guarantee only on a runtime that cannot
  reach the internet any other way. Sprites' policy is DNS-based, so "the name
  is blocked" and "the address is blocked" are different claims and this module
  measures both. Three verdicts:

    * `:enforced`   — names AND IP literals refused; Phase 1's promise holds.
    * `:dns_only`   — names refused, a bare IP still connects. Egress audit is
                      best-effort against a hostile process; still worth having
                      against a cooperating one.
    * `:unavailable`— the policy endpoint refused or changed nothing.

  Only `:enforced` means the relay's audit is a guarantee. The other two are
  honest failures to record rather than a reason not to ship (master §0).
  """

  alias Sixnet.Overlay

  @doc """
  The rules a case Sprite gets: everything the overlay itself needs, then deny.

  Three exceptions and no more — the head (control plane), DERP (relay, when the
  direct UDP path does not form) and the gateway's public bootstrap hostname.
  Everything the build needs after that (github.com, registry.npmjs.org, the
  package mirrors) goes through the relay like everything else, which is the
  point.
  """
  @spec rules() :: [map()]
  def rules do
    config = Application.get_env(:sixnet, Overlay, [])

    allow =
      [
        Keyword.fetch!(config, :head_host),
        Keyword.fetch!(config, :derp_host),
        Keyword.fetch!(config, :bootstrap_host)
      ]
      |> Enum.map(&%{action: "allow", domain: &1})

    allow ++ [%{action: "deny", domain: "*"}]
  end
end
