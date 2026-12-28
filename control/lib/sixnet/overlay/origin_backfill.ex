defmodule Sixnet.Overlay.OriginBackfill do
  @moduledoc """
  Queues one bounded organization batch of existing configs missing origin or grant organization IDs.

  Page with `after_node_id`; restart without it to retry unfinished renders.
  Called outside a transaction, a repeat joins the render already waiting for
  a node, and the renderer writes only changed documents. This never edits a
  stored revision or a node identity.
  """
  import Ecto.Query

  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  def run(organization_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)
    after_id = Keyword.get(opts, :after_node_id)

    if is_integer(limit) and limit in 1..250 do
      newer =
        from c in NodeConfigRevision,
          where: c.node_id == parent_as(:config).node_id,
          where: c.revision > parent_as(:config).revision,
          select: 1

      query =
        from n in Node,
          join: g in NodeGrant,
          on: g.node_id == n.id,
          join: c in NodeConfigRevision,
          as: :config,
          on: c.node_id == n.id,
          where: n.status == :active and g.status == :active,
          where: g.organization_id == ^organization_id,
          where: not exists(subquery(newer)),
          where:
            fragment(
              "COALESCE(?->>'origin', '') = '' OR EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(?->'grants', '[]'::jsonb)) AS address_grant WHERE COALESCE(address_grant->>'org_id', '') = '')",
              c.rendered,
              c.rendered
            ),
          order_by: n.id,
          limit: ^limit,
          select: n.id

      query = if after_id, do: where(query, [n], n.id > ^after_id), else: query
      ids = Repo.all(query)

      with {:ok, jobs} <- RenderWorker.enqueue(ids, Keyword.get(opts, :oban, Oban)) do
        {:ok, %{selected: length(ids), queued: length(jobs), next: List.last(ids)}}
      end
    else
      {:error, :invalid_batch_limit}
    end
  end
end
