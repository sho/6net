defmodule Sixnet.Overlay.RenderMark do
  @moduledoc """
  When a node was last rendered, and what came of it.

  One row per node — the node IS the primary key — so a mark is where the
  renderer has got to and not a history of where it has been. The history is
  `world_revisions` and `node_config_revisions`; this is the watermark beside
  them.

  ## Why the revisions could not answer this

  Four of the six outcomes write no revision, and a fifth writes one at most
  once. A render whose facts moved but whose documents did not writes nothing
  (`:unchanged`), and neither does a revoked node, a node holding no grant
  anywhere, or a node in an organization that has no gateway yet; a node
  placed only in closed organizations writes its empty World once and nothing
  after (`:closed`). A reconciler comparing each node's newest event
  against its newest revision would therefore find all of them stale on
  every pass, forever, and re-render them every minute for as long as they
  existed. The mark is written whatever happened, so "this node has been
  looked at, and this is what was true" is a fact the reconciler can read.

  ## What `rendered_at` means

  The database's `clock_timestamp()`, read **after** the `overlay:render` lock
  is held and **before** the moment the render's one snapshot is of
  (`Sixnet.Overlay.Render.Store.locked_snapshot/1`). So the promise it carries
  is one-directional and that is the useful direction: every event that had
  committed by this instant was visible to the queries that followed it. An
  event that committed after it may or may not have been seen, which is
  exactly what `Sixnet.Overlay.Renders` compares against — with slack, because
  the event carries its writer's clock at INSERT and not at commit.

  Derived state with one writer (`Sixnet.Overlay.Render.Store`), like every
  other rendered row: no append-only trigger, no `ledger_spec/0`, and free to
  be deleted with its node.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Node

  # The renderer's six endings. `:error` is not among them: a render that
  # failed rolled its transaction back, and a mark written by a render that
  # did not happen is a watermark that lies.
  @outcomes [:rendered, :unchanged, :revoked, :ungranted, :awaiting_gateway, :closed]

  @primary_key false

  schema "overlay_render_marks" do
    field :rendered_at, :utc_datetime_usec
    field :outcome, Ecto.Enum, values: @outcomes

    belongs_to :node, Node, primary_key: true
  end

  @fields [:node_id, :rendered_at, :outcome]

  @doc "The outcomes a mark may record."
  @spec outcomes() :: [atom()]
  def outcomes, do: @outcomes

  @doc false
  def changeset(mark, attrs) do
    mark
    |> cast(attrs, @fields)
    |> validate_required(@fields)
  end
end
