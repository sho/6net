defmodule Sixnet.Overlay.NodePresence do
  @moduledoc """
  One ephemeral row per node, overwritten in place.

  **Presence is not a fact.** `last_seen_at`, the current endpoint and the
  direct/relayed state are measurements, not events: a ledger that recorded
  them would stop being replayable and would grow without bound (design §3).
  So this table has no stream, no projection and no append-only trigger, and a
  row lost to a truncate costs one heartbeat interval.

  `peer_paths` and `local_addresses` are typed ephemeral observations, replaced
  on every heartbeat. `network_report_version` distinguishes an empty report
  from a connector that predates reporting. `home_derp` names the home region;
  the legacy `relayed` field is NOT evidence about individual peer links.

  Two writers, and they do not overlap. `Sixnet.Overlay.Presence` records
  what the **node** says about itself — its version, its capver, its endpoint,
  whether the path is relayed, its addresses and the listeners it is running.
  `last_probe_at` and `last_probe_ok` are the **mothership's** own measurement
  and belong to S4's gateway probe; a heartbeat's upsert does not touch them.

  `services` is `[{"kind", "port"}]` as the node reported it — evidence, not a
  declaration. S5 is what turns a report into `node_service_events.declared`,
  and that is where the kinds and ports are validated against
  `Sixnet.Overlay.NodeService`. Recording it verbatim is the point: a node
  advertising something we do not accept is a thing an operator needs to be
  able to see.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.LocalAddress
  alias Sixnet.Overlay.PeerPath
  alias Sixnet.Overlay.Node

  schema "node_presence" do
    field :last_seen_at, :utc_datetime_usec
    field :version, :string
    field :capver, :integer
    field :endpoint, :string
    field :relayed, :boolean
    field :addresses, {:array, :string}, default: []
    field :services, {:array, :map}, default: []

    field :network_report_version, :integer
    field :network_reported_at, :utc_datetime_usec
    field :home_derp, :string
    embeds_many :peer_paths, PeerPath, on_replace: :delete
    embeds_many :local_addresses, LocalAddress, on_replace: :delete

    field :last_probe_at, :utc_datetime_usec
    field :last_probe_ok, :boolean

    belongs_to :node, Node

    timestamps()
  end

  @doc """
  Casts what the **node** says about itself, and nothing else.

  `node_id` and `last_seen_at` are deliberately not castable: they are the
  server's, put on by `Sixnet.Overlay.Presence.record/2` after this. The row
  belongs to the node that presented the credential rather than to whichever id
  the heartbeat named, and a clock the thing being measured controls is not a
  measurement. Both columns are `NOT NULL`, so the database is the last word.

  `addresses` and `services` carry a default of `[]` and so can never be
  missing — a `validate_required` on them would be a rule that cannot fail. A
  heartbeat that mentions neither is a node reporting neither, which is a
  reading and not an error.
  """
  def changeset(presence, attrs) do
    presence
    |> cast(attrs, [
      :version,
      :capver,
      :endpoint,
      :relayed,
      :addresses,
      :services,
      :network_report_version,
      :home_derp
    ])
    |> validate_inclusion(:network_report_version, [1])
    |> validate_length(:home_derp, max: 64)
    |> cast_embed(:peer_paths)
    |> cast_embed(:local_addresses)
    |> unique_constraint(:node_id)
    |> foreign_key_constraint(:node_id)
  end
end
