defmodule Sixnet.Overlay.NodeKey do
  @moduledoc """
  One interval during which a node held one WireGuard key.

  A projection of `node_events`' `enrolled`, `key_rotated` and `key_expired`.
  The database refuses two overlapping intervals for one node
  (`node_keys_no_overlapping_intervals`, an `EXCLUDE USING gist`), so "a node
  has at most one live key" is a fact the schema cannot violate rather than a
  promise the rotation code makes.

  An interval runs forwards, and the changeset says so. The `tsrange` the
  EXCLUDE constraint builds refuses a backwards one by raising a
  `Postgrex.Error` — an exception out of the ledger's projection, whose
  contract is a two-tuple — so a `key_expired` that claims to predate the key
  it closes is `{:error, changeset}` here instead.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Node

  schema "node_keys" do
    field :node_key, :string
    field :active_from, :utc_datetime_usec
    field :active_until, :utc_datetime_usec

    belongs_to :node, Node

    timestamps()
  end

  @doc false
  def changeset(node_key, attrs) do
    node_key
    |> cast(attrs, [:node_id, :node_key, :active_from, :active_until])
    |> validate_required([:node_id, :node_key, :active_from])
    |> unique_constraint(:node_key)
    |> exclusion_constraint(:node_id, name: :node_keys_no_overlapping_intervals)
    |> validate_forwards_interval()
  end

  @doc """
  The changeset of an interval whose key is on record already: the error the
  unique index gives, for a caller that has read the key and does not insert.
  """
  @spec on_record(map()) :: Ecto.Changeset.t()
  def on_record(attrs) do
    changeset = changeset(%__MODULE__{}, attrs)

    %{error_message: message, error_type: type, constraint: name} =
      Enum.find(changeset.constraints, &(&1.field == :node_key))

    changeset = add_error(changeset, :node_key, message, constraint: type, constraint_name: name)
    %{changeset | action: :insert}
  end

  defp validate_forwards_interval(changeset) do
    active_from = get_field(changeset, :active_from)
    active_until = get_field(changeset, :active_until)

    if active_from && active_until && DateTime.before?(active_until, active_from) do
      add_error(changeset, :active_until, "must not precede active_from")
    else
      changeset
    end
  end
end
