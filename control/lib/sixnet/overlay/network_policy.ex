defmodule Sixnet.Overlay.NetworkPolicy do
  @moduledoc """
  One organization's Tailscale-style HuJSON access control policy.

  A network with no policy row (or one whose `raw_policy` is `nil`) has no ACL
  rules of its own and enforces default-deny plus live `reach_grants`.

  Every column here is a projection of `Sixnet.Overlay.NetworkPolicyEvent`.
  Nothing else writes them, and
  `mix ledger.rebuild --ledger overlay_network_policies` rewrites all of them
  from the stream.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network

  @empty_etag "empty"

  @doc "The ETag value representing an absent or cleared policy."
  @spec empty_etag() :: String.t()
  def empty_etag, do: @empty_etag

  schema "network_policies" do
    field :raw_policy, :string
    field :parsed_policy, :map
    field :etag, :string, default: @empty_etag
    field :revision, :integer, default: 0

    belongs_to :organization, Network

    timestamps()
  end

  @doc false
  def changeset(policy, attrs) do
    policy
    |> cast(attrs, [:organization_id, :raw_policy, :parsed_policy, :etag, :revision])
    |> validate_required([:organization_id, :etag, :revision])
    |> validate_number(:revision, greater_than_or_equal_to: 0)
    |> unique_constraint(:organization_id)
    |> foreign_key_constraint(:organization_id)
  end
end
