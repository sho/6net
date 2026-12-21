defmodule Sixnet.Overlay.OrgLinks do
  @moduledoc """
  Bilateral cross-organization links backed by projected guest `NodeGrant`s.

  A provider organization offers a link to a consumer organization (minting a
  one-time offer token) and declares `exports` in its network policy. Once the
  consumer organization accepts the link with that token, `sync_link/2` projects
  scoped guest `NodeGrant`s inside the consumer's `/80` for every exported
  provider node.

  Because guest addresses live inside the consumer's `/80`, RFC 6724 OS source
  address selection and `tsnode.SourceFor` always choose the consumer org's
  source IP cleanly—even on multi-org devices—and MagicDNS gives linked nodes
  first-class names (`<label>.<provider-slug>.<consumer-slug>.<base>` and
  `<label>.<provider-slug>.<base>`).

  Either organization may revoke the link at any moment, immediately
  deactivating all guest grants and tearing down every filter edge.
  """

  import Ecto.Query

  alias Sixnet.AfterCommit
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.Repo

  @token_prefix "6nl_"

  @doc """
  Creates a pending link offer from `provider_org` to the open network named by
  `consumer_slug`. Returns `{:ok, link, raw_token}` (the token is shown once).
  """
  @spec offer(term(), Network.t(), String.t()) ::
          {:ok, OrgLink.t(), String.t()}
          | {:error, :not_found | :self_link | :organization_closed | :already_linked | term()}
  def offer(_actor, %Network{closed_at: closed}, _slug) when not is_nil(closed),
    do: {:error, :organization_closed}

  def offer(_actor, %Network{tenant_id: nil}, _slug), do: {:error, :not_found}

  def offer(_actor, %Network{} = provider_org, consumer_slug) when is_binary(consumer_slug) do
    slug = String.trim(consumer_slug)

    consumer_org =
      from(n in Network,
        where: n.slug == ^slug and n.tenant_id == ^provider_org.tenant_id and is_nil(n.closed_at)
      )
      |> Repo.one()

    case consumer_org do
      nil ->
        {:error, :not_found}

      %Network{id: id} when id == provider_org.id ->
        {:error, :self_link}

      %Network{} = consumer_org ->
        raw_token =
          @token_prefix <> (:crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false))

        hash = token_hash(raw_token)

        %OrgLink{}
        |> OrgLink.changeset(%{
          provider_org_id: provider_org.id,
          consumer_org_id: consumer_org.id,
          status: :pending,
          token_hash: hash
        })
        |> Repo.insert()
        |> case do
          {:ok, link} ->
            link = Repo.preload(link, [:provider_org, :consumer_org])
            ResourceChanges.announce(provider_org.id, "org_links", link.id)
            {:ok, link, raw_token}

          {:error, %Ecto.Changeset{} = cs} ->
            if Keyword.has_key?(cs.errors, :provider_org_id),
              do: {:error, :already_linked},
              else: {:error, cs}
        end
    end
  end

  @doc """
  Accepts a pending link offer on behalf of `consumer_org` using the one-time
  offer token, activating the link and projecting any currently exported
  provider nodes into `consumer_org`'s `/80`.
  """
  @spec accept(term(), Network.t(), String.t()) ::
          {:ok, OrgLink.t()} | {:error, :not_found | :organization_closed | term()}
  def accept(_actor, %Network{closed_at: closed}, _token) when not is_nil(closed),
    do: {:error, :organization_closed}

  def accept(actor, %Network{id: consumer_id}, raw_token) when is_binary(raw_token) do
    hash = token_hash(String.trim(raw_token))
    now = DateTime.utc_now()

    result =
      AfterCommit.transact(fn ->
        link =
          from(l in OrgLink,
            where:
              l.consumer_org_id == ^consumer_id and l.status == :pending and
                l.token_hash == ^hash,
            lock: "FOR UPDATE"
          )
          |> Repo.one()

        case link do
          nil ->
            {:error, :not_found}

          %OrgLink{} = pending ->
            with {:ok, active} <-
                   pending
                   |> OrgLink.changeset(%{
                     status: :active,
                     accepted_at: now,
                     token_hash: nil
                   })
                   |> Repo.update() do
              ResourceChanges.announce(active.provider_org_id, "org_links", active.id)
              ResourceChanges.announce(active.consumer_org_id, "org_links", active.id)
              {:ok, Repo.preload(active, [:provider_org, :consumer_org])}
            end
        end
      end)

    case result do
      {:ok, link} ->
        :ok = sync_link(actor, link)
        {:ok, link}

      error ->
        error
    end
  end

  @doc """
  Revokes an open (`pending` or `active`) link from either side, immediately
  deactivating every projected guest `NodeGrant` in the consumer org and
  re-rendering affected nodes.
  """
  @spec revoke(term(), Network.t(), Ecto.UUID.t()) ::
          {:ok, OrgLink.t()} | {:error, :not_found | term()}
  def revoke(actor, %Network{id: org_id}, link_id) when is_binary(link_id) do
    now = DateTime.utc_now()

    result =
      AfterCommit.transact(fn ->
        link =
          from(l in OrgLink,
            where:
              l.id == ^link_id and
                (l.provider_org_id == ^org_id or l.consumer_org_id == ^org_id),
            lock: "FOR UPDATE"
          )
          |> Repo.one()

        case link do
          nil ->
            {:error, :not_found}

          %OrgLink{status: :revoked} = already ->
            {:ok, Repo.preload(already, [:provider_org, :consumer_org])}

          %OrgLink{} = open ->
            with {:ok, revoked} <-
                   open
                   |> OrgLink.changeset(%{status: :revoked, revoked_at: now, token_hash: nil})
                   |> Repo.update() do
              ResourceChanges.announce(revoked.provider_org_id, "org_links", revoked.id)
              ResourceChanges.announce(revoked.consumer_org_id, "org_links", revoked.id)
              {:ok, Repo.preload(revoked, [:provider_org, :consumer_org])}
            end
        end
      end)

    case result do
      {:ok, link} ->
        deactivate_guests_for_link(actor, link)
        {:ok, link}

      error ->
        error
    end
  end

  @doc "Lists all non-revoked outgoing (provider) and incoming (consumer) links for `org_id`."
  @spec list(Ecto.UUID.t()) :: %{outgoing: [OrgLink.t()], incoming: [OrgLink.t()]}
  def list(org_id) when is_binary(org_id) do
    outgoing =
      from(l in OrgLink,
        where: l.provider_org_id == ^org_id and l.status in [:pending, :active],
        order_by: [desc: l.inserted_at],
        preload: [:provider_org, :consumer_org]
      )
      |> Repo.all()

    incoming =
      from(l in OrgLink,
        where: l.consumer_org_id == ^org_id and l.status in [:pending, :active],
        order_by: [desc: l.inserted_at],
        preload: [:provider_org, :consumer_org]
      )
      |> Repo.all()

    %{outgoing: outgoing, incoming: incoming}
  end

  @doc "Reconciles guest grants for every active outgoing link of `provider_org_id`."
  @spec sync_provider(term(), Ecto.UUID.t()) :: :ok
  def sync_provider(actor, provider_org_id) when is_binary(provider_org_id) do
    from(l in OrgLink,
      where: l.provider_org_id == ^provider_org_id and l.status == :active,
      preload: [:provider_org, :consumer_org]
    )
    |> Repo.all()
    |> Enum.each(&sync_link(actor, &1))

    :ok
  end

  @doc """
  Reconciles projected guest `NodeGrant`s in `link.consumer_org` to match
  `link.provider_org`'s current `exports` policy.
  """
  @spec sync_link(term(), OrgLink.t()) :: :ok
  def sync_link(actor, %OrgLink{status: :active} = link) do
    link = Repo.preload(link, [:provider_org, :consumer_org])
    provider = link.provider_org
    consumer = link.consumer_org

    if Network.closed?(provider) or Network.closed?(consumer) do
      :ok
    else
      exported = compute_provider_exports(provider.id, consumer.slug)
      exported_node_ids = MapSet.new(Map.keys(exported))

      existing_guests =
        from(g in NodeGrant,
          where:
            g.organization_id == ^consumer.id and g.link_id == ^link.id and g.status == :active
        )
        |> Repo.all()

      # Ensure active guest grants for all currently exported nodes
      for {node_id, %{source_label: source_label}} <- exported do
        desired_label = "#{source_label}.#{provider.slug}"
        _ = Grants.ensure_link_guest(actor, node_id, consumer, link.id, desired_label)
      end

      # Deactivate any guest grants no longer exported
      removed_node_ids =
        for guest <- existing_guests, not MapSet.member?(exported_node_ids, guest.node_id) do
          _ = Grants.deactivate_link_guest(actor, guest, "export removed")
          guest.node_id
        end

      # Re-render consumer org nodes + all touched provider nodes so export ip
      # ceiling updates propagate immediately.
      AfterCommit.transact(fn ->
        {:ok, _} = RenderWorker.enqueue_organization(consumer.id)
        {:ok, _} = RenderWorker.enqueue(Map.keys(exported) ++ removed_node_ids)
        {:ok, :ok}
      end)

      :ok
    end
  end

  def sync_link(_actor, %OrgLink{}), do: :ok

  @doc """
  Deactivates any active link-guest grants for `node_id` that originated from
  `provider_org_id` (called when `node_id` loses its grant in `provider_org_id`).
  """
  @spec deactivate_node_exports(term(), Ecto.UUID.t(), Ecto.UUID.t()) :: :ok
  def deactivate_node_exports(actor, node_id, provider_org_id) do
    guests =
      from(g in NodeGrant,
        join: l in OrgLink,
        on: l.id == g.link_id,
        where:
          g.node_id == ^node_id and g.status == :active and l.provider_org_id == ^provider_org_id
      )
      |> Repo.all()

    Enum.each(guests, &Grants.deactivate_link_guest(actor, &1, "provider node deactivated"))
    :ok
  end

  @doc """
  Loads the active incoming-link context for `consumer_org_id`:
    * `:links_by_id` — `%{link_id => %{provider_slug: slug, provider_org_id: id}}`
    * `:link_ceilings` — `%{{link_id, node_id} => [{proto, {first, last}}]}`
    * `:provider_slugs` — `MapSet` of active provider org slugs
  """
  @spec consumer_link_context(Ecto.UUID.t()) :: %{
          links_by_id: map(),
          link_ceilings: map(),
          provider_slugs: MapSet.t(String.t())
        }
  def consumer_link_context(consumer_org_id) when is_binary(consumer_org_id) do
    links =
      from(l in OrgLink,
        join: p in assoc(l, :provider_org),
        join: c in assoc(l, :consumer_org),
        where:
          l.consumer_org_id == ^consumer_org_id and l.status == :active and
            is_nil(p.closed_at) and is_nil(c.closed_at),
        preload: [provider_org: p, consumer_org: c]
      )
      |> Repo.all()

    links_by_id =
      Map.new(links, fn l ->
        {l.id, %{provider_slug: l.provider_org.slug, provider_org_id: l.provider_org_id}}
      end)

    link_ceilings =
      Enum.reduce(links, %{}, fn link, acc ->
        exports = compute_provider_exports(link.provider_org_id, link.consumer_org.slug)

        Enum.reduce(exports, acc, fn {node_id, %{caps: caps}}, map ->
          Map.put(map, {link.id, node_id}, caps)
        end)
      end)

    provider_slugs = MapSet.new(links, & &1.provider_org.slug)

    %{
      links_by_id: links_by_id,
      link_ceilings: link_ceilings,
      provider_slugs: provider_slugs
    }
  end

  @doc "Consumer org slugs that currently have an active outgoing link from `provider_org_id`."
  @spec active_export_slugs(Ecto.UUID.t()) :: MapSet.t(String.t())
  def active_export_slugs(provider_org_id) when is_binary(provider_org_id) do
    from(l in OrgLink,
      join: c in assoc(l, :consumer_org),
      where:
        l.provider_org_id == ^provider_org_id and l.status == :active and is_nil(c.closed_at),
      select: c.slug
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp compute_provider_exports(provider_org_id, consumer_slug) do
    case Repo.get_by(NetworkPolicy, organization_id: provider_org_id) do
      %NetworkPolicy{parsed_policy: %{} = parsed} ->
        grants =
          NodeGrant
          |> where(
            [g],
            g.organization_id == ^provider_org_id and g.status == :active and is_nil(g.link_id)
          )
          |> preload(:organization)
          |> Repo.all()

        services =
          NodeService
          |> where([s], s.organization_id == ^provider_org_id and s.status == :approved)
          |> Repo.all()

        claims = Policies.claims_with_handles(provider_org_id)

        Compiler.compile_exports(parsed, consumer_slug, %{
          grants: grants,
          services: services,
          claims: claims
        })

      _none ->
        %{}
    end
  end

  defp deactivate_guests_for_link(actor, %OrgLink{id: link_id, consumer_org_id: consumer_id}) do
    guests =
      from(g in NodeGrant,
        where: g.organization_id == ^consumer_id and g.link_id == ^link_id and g.status == :active
      )
      |> Repo.all()

    Enum.each(guests, &Grants.deactivate_link_guest(actor, &1, "link revoked"))

    if guests != [] do
      AfterCommit.transact(fn ->
        {:ok, _} = RenderWorker.enqueue_organization(consumer_id)
        {:ok, _} = RenderWorker.enqueue(Enum.map(guests, & &1.node_id))
        {:ok, :ok}
      end)
    end

    :ok
  end

  defp token_hash(token), do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
end
