defmodule Sixnet.Overlay.IngressVerifierTest do
  @moduledoc """
  S3's peer verifier, which verifies nothing and says so.

  Two conditions have to hold before it believes an `X-Overlay-Peer` header,
  and the whole of this file is that neither of them is enough alone. It writes
  the application env both conditions are read from, so it is `async: false`:
  the setting is installation-wide and a test that changed it under an async
  neighbour would be testing that neighbour's timing.
  """

  use ExUnit.Case, async: false

  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.Ingress.InsecureLoopback

  setup do
    configured = Application.get_env(:sixnet, Ingress, [])
    on_exit(fn -> Application.put_env(:sixnet, Ingress, configured) end)

    :ok
  end

  defp insecure(enabled) do
    Application.put_env(
      :sixnet,
      Ingress,
      Keyword.put(Application.get_env(:sixnet, Ingress, []), :insecure_loopback, enabled)
    )
  end

  defp claim(remote_ip),
    do: %{address: "fd06:6e7:0:1::1", signature: nil, timestamp: nil, remote_ip: remote_ip}

  test "it is what this deploy is configured to ask" do
    assert Ingress.verifier() == InsecureLoopback
  end

  describe "with the setting on" do
    setup do
      insecure(true)
    end

    test "a loopback client is believed" do
      assert :ok = InsecureLoopback.verify(claim({127, 0, 0, 1}))
      assert :ok = InsecureLoopback.verify(claim({127, 0, 0, 53}))
      assert :ok = InsecureLoopback.verify(claim({0, 0, 0, 0, 0, 0, 0, 1}))

      # The v4-mapped form a dual-stack listener reports.
      assert :ok = InsecureLoopback.verify(claim({0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001}))
    end

    test "anybody else is not" do
      for remote_ip <- [{10, 0, 0, 4}, {192, 168, 1, 1}, {0, 0, 0, 0, 0, 0, 0, 0}] do
        assert {:error, :peer_unverified} = InsecureLoopback.verify(claim(remote_ip))
      end
    end
  end

  describe "with the setting off" do
    setup do
      insecure(false)
    end

    test "a loopback client is refused too — the setting is the other half" do
      assert {:error, :peer_unverified} = InsecureLoopback.verify(claim({127, 0, 0, 1}))
    end
  end

  test "an unconfigured deployment has no ingress rather than an open one" do
    Application.put_env(:sixnet, Ingress, [])

    assert {:error, :peer_unverified} = InsecureLoopback.verify(claim({127, 0, 0, 1}))
  end
end
