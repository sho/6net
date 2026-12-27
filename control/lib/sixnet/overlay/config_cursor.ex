defmodule Sixnet.Overlay.ConfigCursor do
  @moduledoc """
  The config revision each node last said it holds.

  A node pulls its config document with `since=<revision>`, and the revision it
  names is one it has applied: the connector advances its cursor only after it
  has taken a document on, the gateway and the roots it is told to trust
  included. So the `since` on a poll is the node's own word for which document
  it is acting on, and this is where that word is kept.

  It exists for one question — which nodes hold a document that carries a root
  the gateway is about to be given a certificate under
  (`Sixnet.Overlay.CARotation`). A document being rendered is not a document
  being held: a node that is switched off has the one it had.

  **Not a ledger, and not presence.** It is one row per node, overwritten in
  place, and a row lost costs one poll. It is beside `node_presence` rather
  than in it because a heartbeat rewrites that whole row from what the node
  said, and a node polls for its config before its first heartbeat.

  ## A steady fleet writes nothing

  A node polls again every time its window closes, naming the same revision
  until its document moves. `record/2` reads the row and writes only when the
  revision differs, so the cost of a node that is up to date is one read by
  primary key per poll.

  A poll with no `since` says nothing about what the node holds — it is how a
  node asks for the whole document — and leaves the row as it was. So does a
  `since` too large to be a revision: the number is the node's to choose, and
  one the column cannot hold must not turn its poll into an error.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Sixnet.Overlay.Node
  alias Sixnet.Repo

  @primary_key false
  schema "node_config_cursors" do
    belongs_to :node, Node, type: :binary_id, primary_key: true
    field :revision, :integer
    field :at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  # The largest `bigint`.
  @largest 9_223_372_036_854_775_807

  @doc """
  Notes that `node` holds `revision`, if that is news.

  `at` is when this service first heard it, on this service's clock.
  """
  @spec record(Node.t(), non_neg_integer() | nil) :: :ok
  def record(%Node{}, nil), do: :ok

  def record(%Node{}, revision) when is_integer(revision) and revision > @largest, do: :ok

  def record(%Node{id: node_id}, revision) when is_integer(revision) do
    held =
      Repo.one(
        from(cursor in __MODULE__, where: cursor.node_id == ^node_id, select: cursor.revision)
      )

    if held != revision do
      Repo.insert!(
        %__MODULE__{node_id: node_id, revision: revision, at: DateTime.utc_now()},
        on_conflict: {:replace, [:revision, :at]},
        conflict_target: [:node_id]
      )
    end

    :ok
  end
end
