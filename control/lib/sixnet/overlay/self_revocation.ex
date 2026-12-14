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

  def revoke(id, credential) when is_binary(id) and is_binary(credential) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Node{} = node <- Repo.get(Node, id),
         true <- Credentials.verify(credential, node.node_credential_hash) do
      revoke_confirmed(node, credential)
    else
      :error -> unknown_identity(credential)
      nil -> unknown_identity(credential)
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
