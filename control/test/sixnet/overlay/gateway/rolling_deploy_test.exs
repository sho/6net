defmodule Sixnet.Overlay.Gateway.RollingDeployTest do
  @moduledoc """
  The app's half of "a rolling `kamal deploy` keeps the gateway up and the next
  app container reachable" (master §S4's third "Done when").

  The gateway does not roll with the app: `kamal deploy` replaces the app
  container and leaves the accessory alone, which is what the Go half
  (`node/internal/gateway/rolling_test.go`) proves from the other side. What is
  left to prove here is that the container arriving mid-roll believes the
  headers the gateway is already minting — because for the length of a roll the
  gateway is signing against a listener that is being replaced under it.

  There is no key cache to rebuild and no warm-up: `IngressSignature` reads the
  configured secret from application env on **every** call, which is the whole
  reason a header minted a second before a restart verifies a second after it.
  Standing the config back up is all a restart does to this module — that
  property is what these tests pin, so a later optimisation that derives a key
  once at boot cannot land without answering the rollout question.

  `async: false`: two of these move the configured ingress secret, and that
  setting is installation-wide.
  """

  use ExUnit.Case, async: false

  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.IngressSignature
  alias Sixnet.Overlay.Listener

  @peer "fd06:6e7:0:1::2"

  setup do
    configured = Application.get_env(:sixnet, Ingress, [])
    on_exit(fn -> Application.put_env(:sixnet, Ingress, configured) end)

    :ok
  end

  defp configure(secret) do
    Application.put_env(
      :sixnet,
      Ingress,
      Keyword.put(Application.get_env(:sixnet, Ingress, []), :ingress_secret, secret)
    )

    :ok
  end

  test "a peer signature minted before an app restart still verifies after it" do
    configured = Application.get_env(:sixnet, Ingress)
    {peer, unix_ts, signature} = IngressSignature.mint(@peer)

    # A restart, as far as this module can tell: the configured secret goes away
    # with the old container and comes back with the new one. Nothing else about
    # the module is state, which is the property being pinned — so the blanked
    # window is asserted too, or the two `put_env`s would only be proving that
    # application env round-trips. Unconfigured is a raise and not a refusal:
    # `secrets/0` chose a loud failure over signing with `nil`.
    Application.put_env(:sixnet, Ingress, [])

    assert_raise RuntimeError, ~r/OVERLAY_INGRESS_SECRET is not set/, fn ->
      IngressSignature.verify(peer, unix_ts, signature)
    end

    Application.put_env(:sixnet, Ingress, configured)

    assert {:ok, ^peer} = IngressSignature.verify(peer, unix_ts, signature)
  end

  test "a rotation window spans the roll: a header signed under the outgoing secret still verifies" do
    # The real rolling-deploy hazard for this module. The gateway and the app
    # are two containers that roll separately, so there is no instant at which
    # both change secret — sign under the old one, move it to the previous slot
    # the way a deploy does, and the header a gateway minted a moment ago is
    # still believed.
    configure("the outgoing secret")
    {peer, unix_ts, signature} = IngressSignature.mint(@peer)

    configure(["the incoming secret", "the outgoing secret"])

    assert {:ok, ^peer} = IngressSignature.verify(peer, unix_ts, signature)

    # And the new container signs with the new value while it does: a previous
    # secret is something this deployment still believes, not something it still
    # says. Closing the window is then dropping the second slot, with nothing
    # in flight to lose.
    assert IngressSignature.sign(@peer, unix_ts) != signature

    configure("the incoming secret")

    assert {:error, :bad_signature} = IngressSignature.verify(peer, unix_ts, signature)
  end

  @tag skip: "needs the node and head endpoints, which are not copied yet"
  test "the listener's boot config is there, so the next container binds the same port" do
    overlay = Application.get_env(:sixnet, :overlay)

    # Read at boot and never again: `Sixnet.Application` asks whether to add
    # the child and `Sixnet.Overlay.Listener.start_link/1` merges the rest of
    # this keyword list once. That is why it is the one thing a replaced
    # container has to find already written down — a gateway forwarding to
    # `gentility:<port>` over the docker network is naming a port the new
    # container read from config, not one it negotiated.
    assert overlay[:plug] == SixnetWeb.OverlayRouter
    assert Listener.bind_ip(overlay) == {127, 0, 0, 1}
    assert is_integer(overlay[:port])

    # The agreement this would most like to check is out of reach from here:
    # the app's `OVERLAY_PORT` and the port inside the `gateway` accessory's
    # `OVERLAY_UPSTREAM` are two literals in `config/deploy.production.yml`,
    # read by a release and by a Go binary. Keeping them equal is a
    # deploy-config review item, not something this env can assert.
  end
end
