defmodule Sixnet.Overlay.DerpContractTest do
  @moduledoc """
  P1: Phoenix's `DXAL` and `DXRV` bytes are DERPEX's.

  The fixtures and SHA-256s are copied from DERPEX's
  `test/derpex/admission/gentility/contract_test.exs` at v0.1.1, its
  language-neutral v1 vectors (ADR 0002). A change to either encoder fails here
  or there.
  """

  use ExUnit.Case, async: true

  alias Sixnet.Overlay.DerpContract
  alias Sixnet.Overlay.DerpRevocation

  @seed Base.decode16!("1010101010101010101010101010101010101010101010101010101010101010")
  @key {"gentility-2026-08", @seed}
  @public_key elem(:crypto.generate_key(:eddsa, :ed25519, @seed), 0)

  @lease %{
    node_key: :binary.copy(<<0xAB>>, 32),
    node_id: "node_01J6",
    organization_id: "org_01J6",
    owner_kind: "deployment",
    deployment_id: "dep_01J6",
    region_id: 17,
    policy_revision: 42,
    quota_revision: 7,
    issued_at_ms: 1_000,
    expires_at_ms: 2_000,
    node_connection_limit: 4,
    organization_connection_limit: 40,
    node_bytes_per_second: 10_000_000,
    node_byte_burst: 20_000_000,
    organization_bytes_per_second: 100_000_000,
    organization_byte_burst: 200_000_000
  }

  test "a lease is DERPEX's vector, byte for byte" do
    signed = DerpContract.encode_lease(@lease, @key)

    assert byte_size(signed) == 240

    assert :crypto.hash(:sha256, signed) ==
             Base.decode16!("8FFA3786624F5D5E75B79F6921573B5631C44AC1E50C0F964A3F664E234C6986")
  end

  test "a revocation is DERPEX's vector, byte for byte" do
    signed =
      DerpContract.encode_revocation(
        %{
          node_key: :binary.copy(<<0xAB>>, 32),
          policy_revision: 43,
          revoked_at_ms: 1_800,
          reason: "node-disabled"
        },
        @key
      )

    assert :crypto.hash(:sha256, signed) ==
             Base.decode16!("524424AFA747902BEE9AA6A43A0A7C9AA52A0BEA07F4208AC1D90872809820B9")
  end

  # D5: these two records are pasted into DERPEX's adapter tests, which
  # verify them with its own decoder. If either side's bytes move, one of the
  # two pins fails.
  describe "the joint fixtures (D5)" do
    @test_key {"gentility-test", :binary.copy(<<0x10>>, 32)}

    test "a computer's lease" do
      signed =
        DerpContract.encode_lease(
          %{
            node_key: :binary.copy(<<0x01>>, 32),
            node_id: "019a0000-0000-7000-8000-000000000001",
            organization_id: "019a0000-0000-7000-8000-000000000002",
            owner_kind: "computer@host1",
            deployment_id: "staging",
            region_id: 900,
            policy_revision: 1_764_000_000_123_456,
            quota_revision: 1,
            issued_at_ms: 1_764_000_000_123,
            expires_at_ms: 1_764_000_600_123,
            node_connection_limit: 8,
            organization_connection_limit: 1_024,
            node_bytes_per_second: 0,
            node_byte_burst: 0,
            organization_bytes_per_second: 0,
            organization_byte_burst: 0
          },
          @test_key
        )

      assert :crypto.hash(:sha256, signed) ==
               Base.decode16!("F56C978785F1F4A8DE2178028E519C119FA1F91762E4A99E3400CA9ABB3335F6")
    end

    test "a rotated key's revocation" do
      signed =
        DerpContract.encode_revocation(
          %{
            node_key: :binary.copy(<<0x02>>, 32),
            policy_revision: 1_764_000_000_654_321,
            revoked_at_ms: 1_764_000_300_654,
            reason: "key_rotated"
          },
          @test_key
        )

      assert :crypto.hash(:sha256, signed) ==
               Base.decode16!("1C8BFDAF34346C2EB61308EAEAB2D76787C1515607AC845EC1EA0274088CFF7A")
    end
  end

  describe "with the configured key" do
    test "a lease from admission carries its fields, in milliseconds, under the key's id" do
      node_key = :binary.copy(<<0x01>>, 32)
      issued = ~U[2026-11-24 10:00:00.123456Z]

      signed =
        DerpContract.lease(%{
          node_key: node_key,
          node_id: "019a0000-0000-7000-8000-000000000001",
          organization: "019a0000-0000-7000-8000-000000000002",
          owner_kind: "machine",
          deployment: "staging",
          region_id: 900,
          policy_revision: 1_764_000_000_123_456,
          quota_revision: 1,
          issued_at: issued,
          expires_at: DateTime.add(issued, 10, :minute),
          node_connection_limit: 8,
          organization_connection_limit: 1_024,
          node_bytes_per_second: 0,
          node_byte_burst: 0,
          organization_bytes_per_second: 0,
          organization_byte_burst: 0
        })

      assert {payload, "sixnet-test"} = verified(signed)

      assert <<"DXAL", 1::16, 11::16, "sixnet-test", ^node_key::binary-size(32), rest::binary>> =
               payload

      assert <<36::16, "019a0000-0000-7000-8000-000000000001", 36::16, _org::binary-size(36),
               7::16, "machine", 7::16, "staging", 900::32, 1_764_000_000_123_456::64, 1::64,
               issued_ms::64, expires_ms::64, 8::32, 1_024::32, 0::256>> = rest

      assert issued_ms == DateTime.to_unix(issued, :millisecond)
      assert expires_ms - issued_ms == :timer.minutes(10)
    end

    # The record carries the region in 32 bits, so 4,294,968,197 would be
    # signed as 901. The signer is the last step, and refuses it itself.
    test "a lease for a region a node cannot address is not signed" do
      issued = ~U[2026-11-24 10:00:00.123456Z]

      lease = %{
        node_key: :binary.copy(<<0x01>>, 32),
        node_id: "019a0000-0000-7000-8000-000000000001",
        organization: "019a0000-0000-7000-8000-000000000002",
        owner_kind: "machine",
        deployment: "staging",
        region_id: 901,
        policy_revision: 1,
        quota_revision: 1,
        issued_at: issued,
        expires_at: DateTime.add(issued, 10, :minute),
        node_connection_limit: 8,
        organization_connection_limit: 1_024,
        node_bytes_per_second: 0,
        node_byte_burst: 0,
        organization_bytes_per_second: 0,
        organization_byte_burst: 0
      }

      for region <- [0, -1, 65_536, 4_294_968_197, "901", nil] do
        assert_raise ArgumentError, ~r/a lease is not signed for region/, fn ->
          DerpContract.lease(%{lease | region_id: region})
        end
      end

      for region <- [1, 901, 65_535] do
        assert {_payload, "sixnet-test"} =
                 verified(DerpContract.lease(%{lease | region_id: region}))
      end
    end

    test "a revocation row signs its stored revision and reason" do
      node_key = :binary.copy(<<0x02>>, 32)

      signed =
        DerpContract.revocation(%DerpRevocation{
          node_key: "nodekey:" <> Base.encode16(node_key, case: :lower),
          policy_revision: 1_764_000_000_654_321,
          revoked_at: ~U[2026-11-24 10:05:00.654321Z],
          reason: "key_rotated"
        })

      assert {payload, "sixnet-test"} = verified(signed)

      revoked_ms = DateTime.to_unix(~U[2026-11-24 10:05:00.654321Z], :millisecond)

      assert payload ==
               <<"DXRV", 1::16, 11::16, "sixnet-test", node_key::binary,
                 1_764_000_000_654_321::64, revoked_ms::64, 11::16, "key_rotated">>
    end
  end

  # The configured test key is DERPEX's fixture seed, so its public key is the
  # one DERPEX's own tests verify with.
  defp verified(signed) do
    size = byte_size(signed) - 64
    <<payload::binary-size(^size), signature::binary-size(64)>> = signed
    assert :crypto.verify(:eddsa, :none, payload, signature, [@public_key, :ed25519])

    <<_magic::binary-size(4), 1::16, id_size::16, key_id::binary-size(id_size), _::binary>> =
      payload

    {payload, key_id}
  end
end
