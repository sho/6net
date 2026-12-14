defmodule Sixnet.Overlay.Ingress.InsecureLoopback do
  @moduledoc """
  S3's peer verifier: believe `X-Overlay-Peer` from a loopback client, on a
  deployment that has said it may.

  It verifies **nothing**. The name says so, and so does the setting an
  operator has to turn on before it admits anything:
  `OVERLAY_GATEWAY_INSECURE=1`. Both conditions are required and neither is a
  default — an unset variable means this module refuses every request, which is
  what a deployment with no gateway should look like.

  Two conditions rather than one because either alone is too weak to stand on.
  The setting alone would let anything that could reach the listener name any
  address; loopback alone would make "the listener is bound to 127.0.0.1"
  something an operator could stop being true without noticing. Together they
  are a development affordance that cannot be switched on by accident and
  cannot survive a listener being moved off loopback.

  This is why S3's deployment is dev-only (plan scope pin) and why S4 is the
  slice that makes the overlay listener reachable: it replaces this module with
  one that verifies an HMAC over `peer ‖ unix-ts`, and nothing else about the
  ingress moves.
  """

  @behaviour Sixnet.Overlay.Ingress.PeerVerifier

  @impl Sixnet.Overlay.Ingress.PeerVerifier
  def verify(%{remote_ip: remote_ip}) do
    if enabled?() and loopback?(remote_ip), do: :ok, else: {:error, :peer_unverified}
  end

  defp enabled? do
    Application.get_env(:sixnet, Sixnet.Overlay.Ingress, [])[:insecure_loopback] == true
  end

  # IPv4 127.0.0.0/8 and IPv6 ::1, including the v4-mapped form a dual-stack
  # listener reports. `:inet` has no predicate for this, so it is spelled out.
  defp loopback?({127, _b, _c, _d}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0xFFFF, high, _low}), do: div(high, 0x100) == 127
  defp loopback?(_remote_ip), do: false
end
