defmodule Sixnet.Overlay.SelfRevocation do
  @moduledoc """
  A node may withdraw its own identity even when it cannot reach the overlay.
  The supplied id names the node; its credential only confirms that identity.
  This narrow off-overlay exception grants no access and accepts no client reason.

  It works while an organization the node is granted in is closed: a node
  that withdraws itself only gives up its own access, which the close and
  reopen of an organization leave in place, so nothing is gained by refusing.
  """

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  @dummy_hash String.duplicate("0", 64)

  # A credential is 43 characters. One that is longer than any could be is
  # not hashed: what a request costs before its credential is known good
  # would otherwise be as large as its sender cared to make it.
  @longest_credential 512

  @doc """
  Revokes the node `id` names, for whoever holds its credential.

  What is done before the credential is known to be good is the same for a
  node that is there, one that is not, and one that was never issued a
  credential: at most one read by the key, and one hash and comparison,
  against a dummy where there is no hash to compare with. An id that is not
  one is not read, and a credential too long to be one is neither read nor
  hashed. Nothing answers this route sooner, and nothing counts a caller out
  before it, so that is all that bounds it
  (`SixnetWeb.NodeRevokeController`).

  A node that is revoked already keeps its hash, and its credential is good
  for as long as the row is. Asked again it is answered at once, by that
  first read and no more: the locks and the transaction are for a
  revocation that has still to be made.
  """
  def revoke(id, credential)
      when is_binary(id) and is_binary(credential) and
             byte_size(credential) <= @longest_credential do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Node{node_credential_hash: hash} = node when is_binary(hash) <- Repo.get(Node, id),
         true <- Credentials.verify(credential, hash) do
      if node.status == :revoked, do: {:ok, :revoked}, else: revoke_confirmed(node, credential)
    else
      :error -> unknown_identity(credential)
      nil -> unknown_identity(credential)
      # Never issued a credential: nothing matches, at the cost of a match.
      %Node{} -> unknown_identity(credential)
      false -> {:error, :unauthorized}
    end
  end

  def revoke(_id, _credential), do: {:error, :unauthorized}

  defp unknown_identity(credential) do
    Credentials.verify(credential, @dummy_hash)
    {:error, :unauthorized}
  end

  defp revoke_confirmed(node, credential) do
    actor = Actor.system(:node_self)

    result =
      AfterCommit.transact(fn ->
        seeded = MapSet.new(Nodes.revocation_org_ids(node.id))

        with :ok <- Grants.lock_organizations(MapSet.to_list(seeded)),
             :ok <- Ledger.lock_now(NodeEvent.ledger_spec(), node.id, Repo) do
          current = Repo.get!(Node, node.id)

          cond do
            not Credentials.verify(credential, current.node_credential_hash) ->
              {:error, :unauthorized}

            current.status == :revoked ->
              {:ok, {current, false}}

            true ->
              with :ok <- Nodes.check_revocation_orgs(node.id, seeded),
                   {:ok, revoked} <- Nodes.revoke(actor, current, "node left the network", seeded) do
                {:ok, {revoked, true}}
              end
          end
        end
      end)

    case result do
      {:ok, {_revoked, _changed}} ->
        {:ok, :revoked}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
