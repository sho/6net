defmodule Sixnet.Overlay.JoinMaterialTest do
  @moduledoc """
  The join material has one spelling.

  `Sixnet.Overlay.join_material/2` is the object a joining node is handed
  once and cannot discover: the head to dial, the one-time key, and the gateway
  to exchange with. Its key names are `state.Enrollment`'s JSON field names on
  the Go side, so they are asserted here by name rather than by shape — a
  rename here is a connector that cannot parse what it is given.

  It moved out of `SixnetWeb.MCPAuthController` so the device flow and
  `net_machine_enroll` cannot drift apart; the controller's own end-to-end
  assertions live in
  `test/gentility_web/controllers/device_token_enrollment_test.exs`.
  """

  use Sixnet.DataCase, async: false

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Head.Client

  setup do
    Req.Test.stub(Client, fn conn ->
      ordinal = System.unique_integer([:positive, :monotonic])

      Req.Test.json(conn, %{
        "preAuthKey" => %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
      })
    end)

    scope = overlay_scope_fixture()

    # The gateway has to be standing before there is anything to hand over: the
    # trio is a precondition of the mint, not a garnish on the answer.
    %{service: service} = gateway_fixture(scope)
    machine = machine_fixture(%{organization: network_of(scope)})
    {:ok, minted} = EnrollmentFlow.create_for_machine(scope, machine)
    {:ok, gateway} = Overlay.gateway_endpoint(scope.network_id)

    %{scope: scope, minted: minted, gateway: gateway, service: service}
  end

  test "the eight fields the connector reads, spelled as the connector spells them", ctx do
    material = Overlay.join_material(ctx.minted, ctx.gateway)

    assert material |> Map.keys() |> Enum.sort() ==
             ~w(enrollment_id expires_at gateway_addr gateway_ca gateway_port head_url nonce
                preauth_key)a

    assert material.enrollment_id == ctx.minted.enrollment.id
    assert material.preauth_key == ctx.minted.preauth_key
    assert material.nonce == ctx.minted.nonce
    assert material.expires_at == ctx.minted.enrollment.preauth_expires_at
    assert material.head_url == Overlay.head_control_url()
    assert material.gateway_addr == ctx.gateway.address
    assert material.gateway_port == ctx.service.port
    assert material.gateway_ca =~ "BEGIN CERTIFICATE"
  end

  describe "head_control_url/0" do
    setup do
      original = Application.fetch_env!(:sixnet, Sixnet.Overlay.Head)
      on_exit(fn -> Application.put_env(:sixnet, Sixnet.Overlay.Head, original) end)
      %{config: original}
    end

    test "falls back to the internal base_url when no public url is configured", ctx do
      Application.put_env(
        :sixnet,
        Sixnet.Overlay.Head,
        Keyword.delete(ctx.config, :public_url)
      )

      assert Overlay.head_control_url() == Keyword.fetch!(ctx.config, :base_url)
    end

    test "prefers the public control url the device can actually dial", ctx do
      Application.put_env(
        :sixnet,
        Sixnet.Overlay.Head,
        Keyword.put(ctx.config, :public_url, "https://head.public.example/control")
      )

      assert Overlay.head_control_url() == "https://head.public.example/control"
    end

    test "blank is not a url, and falls back", ctx do
      Application.put_env(
        :sixnet,
        Sixnet.Overlay.Head,
        Keyword.put(ctx.config, :public_url, "   ")
      )

      assert Overlay.head_control_url() == Keyword.fetch!(ctx.config, :base_url)
    end
  end
end
