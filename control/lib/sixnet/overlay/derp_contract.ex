defmodule Sixnet.Overlay.DerpContract do
  @moduledoc """
  The DERP relay's signed records, contract v1 (DERPEX ADR 0002): a lease
  (`DXAL`) admits a node key, and a revocation (`DXRV`) denies every lease for
  it whose policy revision is at most its own.

  Each record is a type magic, a two-byte version and the fields in order.
  Integers are unsigned, big-endian and fixed width. Text is non-empty UTF-8
  behind a 16-bit length. The last 64 bytes are an Ed25519 signature over all
  the bytes before them. DERPEX only verifies: Phoenix alone signs, so no
  relay release can mint a lease.

  Records are signed when served, never stored. Ed25519 is deterministic, so
  one `derp_revocations` row always gives the same bytes, and no key material
  reaches the database.

  The signing key is `OVERLAY_DERP_SIGNING_KEY`, the 32-byte Ed25519 seed in
  base64, under the id `OVERLAY_DERP_SIGNING_KEY_ID`. The relay holds the
  public key under the same id in `DERPEX_GENTILITY_VERIFY_KEYS`. To rotate,
  publish the new public key to the relay first, then sign with it. Keep the
  old one there until every lease it signed has expired, ten minutes.

  `DerpContractTest` signs DERPEX's own `ContractTest` fixtures and compares
  their SHA-256s, so the two sides cannot drift apart unnoticed (P1).
  """

  alias Sixnet.Overlay.DerpAdmission
  alias Sixnet.Overlay.DerpRevocation

  @lease_magic "DXAL"
  @revocation_magic "DXRV"
  @version 1

  @typedoc "A contract v1 lease's fields, by ADR 0002's names."
  @type lease_fields :: %{
          node_key: <<_::256>>,
          node_id: String.t(),
          organization_id: String.t(),
          owner_kind: String.t(),
          deployment_id: String.t(),
          region_id: non_neg_integer(),
          policy_revision: non_neg_integer(),
          quota_revision: non_neg_integer(),
          issued_at_ms: non_neg_integer(),
          expires_at_ms: non_neg_integer(),
          node_connection_limit: non_neg_integer(),
          organization_connection_limit: non_neg_integer(),
          node_bytes_per_second: non_neg_integer(),
          node_byte_burst: non_neg_integer(),
          organization_bytes_per_second: non_neg_integer(),
          organization_byte_burst: non_neg_integer()
        }

  @typedoc "A contract v1 revocation's fields, by ADR 0002's names."
  @type revocation_fields :: %{
          node_key: <<_::256>>,
          policy_revision: non_neg_integer(),
          revoked_at_ms: non_neg_integer(),
          reason: String.t()
        }

  @typedoc "A signing key: its id, and the 32-byte Ed25519 seed."
  @type signing_key :: {String.t(), <<_::256>>}

  @doc """
  Signs the lease `DerpAdmission.authorize/3` answered, with the configured
  key.

  Raises for a region outside 1 to 65,535. The record carries the region in 32
  bits and a node addresses one in 16, so a larger number would be signed as
  another region's. `DerpAdmission` and the settings refuse one first; this is
  the last step, and holds whoever calls it.
  """
  @spec lease(DerpAdmission.lease()) :: binary()
  def lease(%{region_id: region_id} = lease)
      when is_integer(region_id) and region_id in 1..0xFFFF do
    lease
    |> lease_fields()
    |> encode_lease(signing_key())
  end

  def lease(%{region_id: region_id}) do
    raise ArgumentError,
          "a lease is not signed for region #{inspect(region_id)}: " <>
            "a region is a whole number from 1 to 65535"
  end

  @doc "Signs a `derp_revocations` row, with the configured key."
  @spec revocation(DerpRevocation.t()) :: binary()
  def revocation(%DerpRevocation{} = row) do
    row
    |> revocation_fields()
    |> encode_revocation(signing_key())
  end

  @doc "A `DXAL` record for these fields, signed with `key`."
  @spec encode_lease(lease_fields(), signing_key()) :: binary()
  def encode_lease(%{node_key: <<_::256>> = node_key} = lease, {key_id, _seed} = key) do
    sign(
      [
        @lease_magic,
        <<@version::16>>,
        text(key_id),
        node_key,
        text(lease.node_id),
        text(lease.organization_id),
        text(lease.owner_kind),
        text(lease.deployment_id),
        <<
          lease.region_id::32,
          lease.policy_revision::64,
          lease.quota_revision::64,
          lease.issued_at_ms::64,
          lease.expires_at_ms::64,
          lease.node_connection_limit::32,
          lease.organization_connection_limit::32,
          lease.node_bytes_per_second::64,
          lease.node_byte_burst::64,
          lease.organization_bytes_per_second::64,
          lease.organization_byte_burst::64
        >>
      ],
      key
    )
  end

  @doc "A `DXRV` record for these fields, signed with `key`."
  @spec encode_revocation(revocation_fields(), signing_key()) :: binary()
  def encode_revocation(%{node_key: <<_::256>> = node_key} = revocation, {key_id, _seed} = key) do
    sign(
      [
        @revocation_magic,
        <<@version::16>>,
        text(key_id),
        node_key,
        <<revocation.policy_revision::64, revocation.revoked_at_ms::64>>,
        text(revocation.reason)
      ],
      key
    )
  end

  defp lease_fields(lease) do
    lease
    |> Map.take([
      :node_key,
      :node_id,
      :owner_kind,
      :region_id,
      :policy_revision,
      :quota_revision,
      :node_connection_limit,
      :organization_connection_limit,
      :node_bytes_per_second,
      :node_byte_burst,
      :organization_bytes_per_second,
      :organization_byte_burst
    ])
    |> Map.merge(%{
      organization_id: lease.organization,
      deployment_id: lease.deployment,
      issued_at_ms: DateTime.to_unix(lease.issued_at, :millisecond),
      expires_at_ms: DateTime.to_unix(lease.expires_at, :millisecond)
    })
  end

  defp revocation_fields(%DerpRevocation{node_key: "nodekey:" <> hex} = row) do
    %{
      node_key: Base.decode16!(hex, case: :lower),
      policy_revision: row.policy_revision,
      revoked_at_ms: DateTime.to_unix(row.revoked_at, :millisecond),
      reason: row.reason
    }
  end

  # Non-empty and under the 16-bit length, as DERPEX's decoder demands: a
  # record it would refuse is a bug here, so it raises rather than ships.
  defp text(value) when is_binary(value) and value != "" and byte_size(value) <= 0xFFFF do
    true = String.valid?(value)
    <<byte_size(value)::16, value::binary>>
  end

  defp sign(iodata, {_key_id, <<_::256>> = seed}) do
    payload = IO.iodata_to_binary(iodata)
    payload <> :crypto.sign(:eddsa, :none, payload, [seed, :ed25519])
  end

  defp signing_key do
    :sixnet
    |> Application.fetch_env!(Sixnet.Overlay)
    |> Keyword.fetch!(:derp_signing_key)
  end
end
