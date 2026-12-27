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

  `record/2` reads the row and writes only when what the node says differs
  from it, so a node that is up to date costs one read by primary key per
  poll, and a node that says nothing and has no row costs the same.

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
  alias Sixnet.Overlay.Node
  alias Sixnet.Repo

  @primary_key false
  schema "node_trust_reports" do
    belongs_to :node, Node, type: :binary_id, primary_key: true
    field :roots, {:array, :string}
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
  Notes what `node` said it trusts on this poll, if that is news.

  `roots` is what `parse/1` answered. `nil` removes the node's row. `at` is
  when this service first heard it, on this service's clock.
  """
  @spec record(Node.t(), [String.t()] | nil) :: :ok
  def record(%Node{id: node_id}, roots) when is_list(roots) or is_nil(roots) do
    said = from(report in __MODULE__, where: report.node_id == ^node_id)

    case {Repo.one(from(report in said, select: report.roots)), roots} do
      {same, same} ->
        :ok

      {_held, nil} ->
        changed(fn -> Repo.delete_all(said) end)

      {_held, roots} ->
        changed(fn ->
          Repo.insert!(
            %__MODULE__{node_id: node_id, roots: roots, at: DateTime.utc_now()},
            on_conflict: {:replace, [:roots, :at]},
            conflict_target: [:node_id]
          )
        end)
    end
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
