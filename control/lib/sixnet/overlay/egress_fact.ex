defmodule Sixnet.Overlay.EgressFact do
  @moduledoc """
  One recorded egress attempt through an `egress` relay, and — as a second row —
  the byte counts when that connection closed.

  **This is not a ledger and must not become one.** An admission is an action
  that was *attempted* against the network, not a state change to an aggregate:
  Tao tenet 5 (`docs/tao.md:30-33`) puts that in the audit record, and design
  §3 applies the same rule to a refused pre-auth key. Nothing projects from
  these rows and nothing replays them. What they are for is answering "which
  case reached which host, when, and was it allowed" — including every refusal,
  which is the half a permission model would never have written down.

  The table still carries the shared append-only trigger, which is why a byte
  report is a second row (`kind: :closed`, `admit_fact_id` naming the first)
  rather than an UPDATE.

  `test/sixnet/architecture/ledger_test.exs` names this table in
  `@append_only_not_a_ledger` and proves both halves — that the trigger is
  really there, and that no `Sixnet.Ledger.Spec` has claimed the table.
  Silence would not have been a signature.

  ## The case runtime is an `agent_runs` row

  There is no `case_runtimes` table in this codebase: the runtime instance a
  build commissions is named by its `agent_runs` row, exactly as
  `Sixnet.Overlay.Node.case_runtime_id` does.

  ## `changeset/2` attrs are internal-only

  Every foreign key is castable, `organization_id` included, so **no request
  body may reach `changeset/2`** — a relay that could name its own
  `organization_id` could write a fact into somebody else's tenant. This is a
  recorder, not a form. Callers (`Overlay.Egress.admit/2` and `close/2`) build
  the attr map field by field out of rows they have already resolved and
  authorized, and nothing hands it a map that arrived over the wire.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Subjects.Subject

  schema "egress_facts" do
    # Both vocabularies mirror the migration's check constraints exactly, and
    # are enums in Elixir only — the columns are `:string` (house rule).
    field :kind, Ecto.Enum, values: [:admit, :closed]
    field :source_address, EctoNetwork.INET
    field :host, :string
    field :port, :integer
    field :decision, Ecto.Enum, values: [:admit, :refuse]
    field :reason, :string
    field :resolved_addresses, {:array, EctoNetwork.INET}
    field :bytes_to_host, :integer
    field :bytes_from_host, :integer
    field :close_reason, :string

    belongs_to :organization, Network
    belongs_to :relay_node, Node
    belongs_to :source_node, Node
    belongs_to :case_runtime, Subject
    belongs_to :service, NodeService
    belongs_to :admit_fact, __MODULE__

    timestamps(updated_at: false)
  end

  @fields ~w(organization_id relay_node_id source_node_id case_runtime_id service_id
             kind admit_fact_id source_address host port decision reason
             resolved_addresses bytes_to_host bytes_from_host close_reason)a

  @doc false
  def changeset(fact, attrs) do
    fact
    |> cast(attrs, @fields)
    |> validate_required([:organization_id, :kind])
    |> check_constraint(:kind, name: :egress_facts_shape)
    |> check_constraint(:kind, name: :egress_facts_kind)
    |> check_constraint(:decision, name: :egress_facts_decision)
    # A `closed` row may name a given admit at most once (partial unique index
    # `egress_facts_one_close_per_admit`), so a double-close arrives here as a
    # changeset error rather than a raw DB raise. `Egress.close/2` reads that as
    # `{:error, :already_closed}`.
    |> unique_constraint(:admit_fact_id, name: :egress_facts_one_close_per_admit)
  end
end
