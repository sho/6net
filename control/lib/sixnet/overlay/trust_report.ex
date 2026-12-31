defmodule Sixnet.Overlay.TrustReport do
  @moduledoc """
  The roots each node last said it verifies the gateway against.

  A node sends `trust=<fingerprint>,<fingerprint>` with every poll for its
  config document: the SHA-256 of each certificate in the pool its client is
  using for that very request, in lowercase hex. It is read off the pool, not
  off a document, so a node that was handed a new root and has not started
  verifying with it does not name it.

  It exists for one question — which nodes can verify a gateway certificate
  under a given root (`Sixnet.Overlay.CARotation`). Neither a document
  having been rendered nor a node having asked after a revision answers that:
  a node that is switched off holds what it held, and a client can take a
  document and keep the pool it started with.

  **This is the node's word.** Nothing here can check it. A client that names
  a root it does not hold is believed, and is stranded when the gateway
  changes certificate.

  ## What a node says is about one document

  A report is made before the answer to it: the node says what it verifies
  with, and is then handed a document that may change that. So what a node
  said is evidence about the document it had when it said it, and about no
  later one. A node that named one root, was handed two, and has not polled
  since trusts both, and its last report says one.

  So a node also sends `trust_from=<revision>`: the revision of the config
  document its client last installed roots from. It is kept beside the roots
  as `revision`, and `Sixnet.Overlay.CARotation` asks every question of that
  document as well as of the roots, and of every document rendered for the
  node since: whether each carries a root the node names, and whether any
  carries a root it does not name.

  It is kept only when this service holds that revision for that node as the
  poll arrives. A revision that does not exist yet is not a document the node
  can have installed anything from, and keeping it would let a document
  rendered later be counted on a word given before it. A node that names no
  revision, or one this service does not hold, has said what it trusts and
  not what that is true of: `revision` is `nil`, and nothing is decided on
  such a report except that the node names a root. That is a client from
  before clients sent it, and any client between starting and its first
  document, which verifies with the roots it was started with.

  ## After a restore, every node is asked again

  `ask_again/1` takes the document away from every report, and leaves the
  roots each names. `Sixnet.Release.restored/0` calls it when the database was
  put back from a backup. No node then counts as holding a root, or as having
  dropped one, until it has said so again, and a node that named a retired
  root is still listed as trusting it.

  **Not a ledger, and not presence.** One row per node, overwritten in place,
  and a row lost costs one poll.

  ## A poll that says nothing unsays what was said

  A client from before this existed sends no `trust`, and neither does one
  with no pinned pool. Such a poll removes the node's row: the last report is
  the last poll's, and a node that ran a newer client once and an older one
  since is not counted on the newer one's word. So is a `trust` this cannot
  read, which is never an error — a poll is how a node is given the document
  that could fix whatever is wrong with it.

  ## A steady fleet writes nothing

  `record/3` reads the row and writes only when what the node says differs
  from it, so a node that is up to date costs one read by primary key per
  poll, and a node that says nothing and has no row costs the same. A node
  writes once for each document it installs roots from.

  ## Naming a root takes back an acceptance

  An operator can accept a node that will not settle whether it dropped a
  retired root (`Sixnet.Overlay.CAAcceptance`). A report that names the root
  is the node saying the opposite, so the write that records it removes the
  acceptance, for good: the node going quiet again afterwards does not bring
  it back, and the operator has to accept it again knowing what it said.

  The write holds the fleet lock shared, and an acceptance is decided and
  written holding it exclusively (`Sixnet.Overlay.CARotation.accept/3`). So
  no acceptance is being written while this one removes it: one written
  before is committed and is removed, and one asked for after finds a node
  that names the root and is refused.

  ## A change waits for a move of issuance

  A write here changes the answer to the question a move of issuance asks.
  So it is made holding `overlay:ca:fleet` shared, which that move holds
  exclusive from before it asks until it has moved
  (`Sixnet.Overlay.CA`, "The locks"). A node that takes back what it said has
  either done so before the question, and is counted, or does so after
  issuance has moved. Only a changed report takes the lock, so a steady fleet
  does not wait on it either.

  What that cannot hold is a client replaced with an older one after issuance
  has moved: it goes back on its word then, and is where an older client
  always was.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.CAAcceptance
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Repo

  @primary_key false
  schema "node_trust_reports" do
    belongs_to :node, Node, type: :binary_id, primary_key: true
    field :roots, {:array, :string}
    field :revision, :integer
    field :at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  # More than a node is ever told to trust, and few enough to store whatever
  # arrives.
  @most 8

  @doc """
  The fingerprints in a poll's `trust`, sorted, or `nil` when it carries none
  this can read.

  All or nothing: one entry that is not sixty-four lowercase hex digits makes
  the whole value unread, rather than a shorter list the node did not send.
  """
  @spec parse(term()) :: [String.t()] | nil
  def parse(value) when is_binary(value) and byte_size(value) <= @most * 65 do
    roots = String.split(value, ",")

    if length(roots) <= @most and Enum.all?(roots, &fingerprint?/1),
      do: roots |> Enum.uniq() |> Enum.sort(),
      else: nil
  end

  def parse(_absent), do: nil

  defp fingerprint?(<<digits::binary-size(64)>>),
    do: digits |> :binary.bin_to_list() |> Enum.all?(&(&1 in ?0..?9 or &1 in ?a..?f))

  defp fingerprint?(_other), do: false

  @doc """
  The revision in a poll's `trust_from`, or `nil` when it carries none this
  can read: anything but a whole number from zero up, in digits.
  """
  @spec parse_from(term()) :: non_neg_integer() | nil
  def parse_from(value) when is_binary(value) and byte_size(value) in 1..18 do
    case Integer.parse(value) do
      {revision, ""} when revision >= 0 -> revision
      _other -> nil
    end
  end

  def parse_from(_absent), do: nil

  @doc """
  Notes what `node` said it trusts on this poll, if that is news.

  `roots` is what `parse/1` answered. `nil` removes the node's row. `from` is
  what `parse_from/1` answered: the revision the node says its roots are from.
  It is kept when this service holds that revision for the node, and is `nil`
  otherwise. `at` is when this service first heard it, on this service's
  clock.
  """
  @spec record(Node.t(), [String.t()] | nil, non_neg_integer() | nil) :: :ok
  def record(%Node{id: node_id}, roots, from \\ nil)
      when (is_list(roots) or is_nil(roots)) and (is_integer(from) or is_nil(from)) do
    said = from(report in __MODULE__, where: report.node_id == ^node_id)

    case {Repo.one(from(report in said, select: {report.roots, report.revision})), roots} do
      {nil, nil} ->
        :ok

      {_held, nil} ->
        changed(fn -> Repo.delete_all(said) end)

      # Already kept, so already known to be a revision this service holds.
      {{^roots, ^from}, _roots} when is_integer(from) ->
        :ok

      {held, roots} ->
        revision = if held?(node_id, from), do: from

        if held == {roots, revision} do
          :ok
        else
          changed(fn ->
            Repo.insert!(
              %__MODULE__{
                node_id: node_id,
                roots: roots,
                revision: revision,
                at: DateTime.utc_now()
              },
              on_conflict: {:replace, [:roots, :revision, :at]},
              conflict_target: [:node_id]
            )

            # See "Naming a root takes back an acceptance".
            Repo.delete_all(
              from(acceptance in CAAcceptance,
                where: acceptance.node_id == ^node_id and acceptance.root in ^roots
              )
            )
          end)
        end
    end
  end

  @doc """
  Takes away the document that each report is about, so that nothing but the
  roots it names is known of a node until its next poll says more.

  In the caller's transaction, which holds `overlay:ca:fleet` shared, as
  `record/3` does while it writes.
  """
  @spec ask_again(Ecto.Repo.t()) :: :ok
  def ask_again(repo) do
    repo.update_all(from(report in __MODULE__, where: not is_nil(report.revision)),
      set: [revision: nil]
    )

    :ok
  end

  defp held?(_node_id, nil), do: false

  defp held?(node_id, revision) do
    Repo.exists?(
      from(document in NodeConfigRevision,
        where: document.node_id == ^node_id and document.revision == ^revision
      )
    )
  end

  # See "A change waits for a move of issuance".
  defp changed(write) do
    {:ok, :ok} =
      Repo.transact(fn ->
        :ok = CA.lock_fleet(:shared)
        write.()
        {:ok, :ok}
      end)

    :ok
  end
end
