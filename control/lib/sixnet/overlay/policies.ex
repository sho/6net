defmodule Sixnet.Overlay.Policies do
  @moduledoc """
  The only writer of `network_policies`.

  Manages an organization's Tailscale-style HuJSON access control policy via the
  append-only `Sixnet.Overlay.NetworkPolicyEvent` ledger. Every write parses
  HuJSON, validates against the network's `/80` prefix, executes inline `tests`,
  checks optimistic concurrency (`If-Match` / `:expected_etag`) under the
  organization's ledger lock, appends the event, enqueues renders for every node
  in the organization, and announces the change on the tenant events feed.
  """

  import Ecto.Query

  alias Sixnet.AfterCommit
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.NetworkPolicyEvent
  alias Sixnet.Overlay.NetworkPolicyReducer
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.HuJSON
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Policy.Warnings
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.Repo
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject

  @type diagnostic :: %{path: String.t(), message: String.t()}

  @doc """
  One organization's current network policy.

  An organization that has never set a policy returns an empty `%NetworkPolicy{}`
  struct (`raw_policy: nil`, `parsed_policy: nil`, `etag: "empty"`, `revision: 0`).
  """
  @spec get(Ecto.UUID.t()) :: NetworkPolicy.t()
  def get(org_id) when is_binary(org_id) do
    Repo.get_by(NetworkPolicy, organization_id: org_id) ||
      %NetworkPolicy{organization_id: org_id}
  end

  @doc """
  Batch-loads parsed policies for the given organization ids, returning
  `%{org_id => parsed_policy}` only for organizations that hold a non-nil policy.
  """
  @spec parsed_by_org([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => map()}
  def parsed_by_org([]), do: %{}

  def parsed_by_org(org_ids) when is_list(org_ids) do
    from(p in NetworkPolicy,
      where: p.organization_id in ^Enum.uniq(org_ids) and not is_nil(p.parsed_policy),
      select: {p.organization_id, p.parsed_policy}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Whether the organization currently holds an active JSON access policy."
  @spec has_policy?(Ecto.UUID.t()) :: boolean()
  def has_policy?(org_id) when is_binary(org_id) do
    Repo.exists?(
      from(p in NetworkPolicy,
        where: p.organization_id == ^org_id and not is_nil(p.parsed_policy)
      )
    )
  end

  @typedoc """
  What a stored policy has to do with its organization's gateway: the entries
  that name it as a destination and what each is no longer given there, the
  entries that name it as a source, every edge the policy compiled to before
  no rule opened anything at the gateway and does not compile to now, and
  every edge it compiles to now and did not, of which there should be none.
  `listener` is the port of the gateway's own listener, which no policy opens
  or closes, and whether it is still to be approved.
  """
  @type gateway_report :: %{
          network: Network.t(),
          revision: non_neg_integer(),
          listener: %{port: non_neg_integer(), declared?: boolean()} | nil,
          destinations: [Compiler.naming()],
          sources: [Compiler.naming()],
          closed: [Compiler.edge()],
          opened: [Compiler.edge()]
        }

  @typedoc "A stored policy this release's compiler could not take, and what it said."
  @type unread :: %{network: Network.t(), revision: non_neg_integer(), error: String.t()}

  @doc """
  What leaving the gateway out of every destination takes from the policies
  that are stored, one entry for each open organization whose policy names its
  gateway or loses an edge, and how many policies were read. It writes
  nothing.

  `closed` is the difference of two compilations of the stored policy: as
  releases before the rule compiled it (`:gateway_as_named`), and as this one
  does. Both are against the organization as it is rendered, which is with its
  gateway's listener approved: a network whose listener is declared and not
  approved has no node rendered until it is, so the report says what its
  first render gives and not what `*` would reach at a node no release ever
  rendered it reaching. `opened` is the difference the other way: the rule
  only takes away, so anything in it is a fault in the rule and a reason not
  to deploy.

  A stored policy the compiler raises on is not a reason to say nothing of the
  others: it is in `unread`, with what was raised.
  """
  @spec gateway_report() :: %{
          read: non_neg_integer(),
          organizations: [gateway_report()],
          unread: [unread()]
        }
  def gateway_report do
    stored =
      from(policy in NetworkPolicy,
        join: network in Network,
        on: network.id == policy.organization_id,
        where: not is_nil(policy.parsed_policy) and is_nil(network.closed_at),
        where: not is_nil(network.overlay_prefix),
        order_by: [network.tenant_id, network.slug, network.id],
        select: {network, policy}
      )
      |> Repo.all()

    {unread, reports} =
      stored
      |> Enum.map(fn {network, policy} -> gateway_report(network, policy) end)
      |> Enum.split_with(&Map.has_key?(&1, :error))

    %{
      read: length(stored),
      unread: unread,
      organizations:
        Enum.reject(
          reports,
          &(&1.destinations == [] and &1.sources == [] and &1.closed == [] and &1.opened == [])
        )
    }
  end

  # The compiler is handed a policy as it is stored, which an earlier release
  # or a hand may have stored in a shape it does not take. What is raised is
  # that organization's answer and not the report's.
  defp gateway_report(%Network{} = network, %NetworkPolicy{} = policy) do
    loaded = load_eval_opts(network)
    listener = Enum.find(loaded.services, &(&1.kind == :gateway and &1.status != :removed))
    opts = %{loaded | services: Enum.map(loaded.services, &as_rendered/1)}

    now = policy.parsed_policy |> Compiler.compile(opts) |> Enum.uniq()

    before =
      policy.parsed_policy
      |> Compiler.compile(Map.put(opts, :gateway_as_named, true))
      |> Enum.uniq()

    named = Compiler.naming_the_gateway(policy.parsed_policy, opts)

    Map.merge(gateway_difference(before, now), %{
      network: network,
      revision: policy.revision,
      listener: listener && %{port: listener.port, declared?: listener.status == :declared},
      destinations: Enum.filter(named, &(&1.side == :dst)),
      sources: Enum.filter(named, &(&1.side == :src))
    })
  rescue
    error ->
      [said | _rest] = error |> Exception.message() |> String.split("\n")
      %{network: network, revision: policy.revision, error: said}
  end

  # A gateway listener that is declared and not approved, as it is when the
  # network is next rendered.
  defp as_rendered(%NodeService{kind: :gateway, status: :declared} = listener),
    do: %{listener | status: :approved}

  defp as_rendered(service), do: service

  @doc """
  What the rule takes away and what it gives, of the edges a policy compiled
  to `before` it and compiles to `now`.
  """
  @spec gateway_difference([Compiler.edge()], [Compiler.edge()]) ::
          %{closed: [Compiler.edge()], opened: [Compiler.edge()]}
  def gateway_difference(before, now), do: %{closed: before -- now, opened: now -- before}

  @doc """
  Validates a raw HuJSON policy string against the network's `/80` prefix and
  runs its inline `tests` without persisting anything.
  """
  @spec validate(Network.t(), String.t()) ::
          {:ok,
           %{
             parsed: map(),
             tests_passed: non_neg_integer(),
             compiled_rules: non_neg_integer(),
             warnings: [Warnings.warning()]
           }}
          | {:error, :no_prefix | {:invalid_policy, [diagnostic()]}}
  def validate(%Network{overlay_prefix: nil}, _raw_policy), do: {:error, :no_prefix}

  def validate(%Network{} = network, raw_policy) do
    with {:ok, checked, eval_opts} <- check(network, raw_policy) do
      # The one place every edge of a policy is built to be counted.
      edges = Compiler.compile(checked.parsed, eval_opts)
      {:ok, Map.put(checked, :compiled_rules, length(edges))}
    end
  end

  # Whether a policy can be saved, and what a save answers with: it parses, it
  # is valid, its tests pass, and these are its warnings. A save needs this
  # and no count of its edges, which is every pair of devices its rules name:
  # `validate/2` counts them, for whoever asks without saving.
  defp check(%Network{} = network, raw_policy) do
    with {:ok, decoded} <- wrap_diagnostics(HuJSON.parse(raw_policy)),
         {:ok, parsed} <- wrap_diagnostics(Validator.validate(decoded, network.overlay_prefix)),
         eval_opts = load_eval_opts(network),
         {:ok, tests_passed} <- wrap_diagnostics(Tester.run(parsed, network, eval_opts)) do
      warnings = Warnings.check(parsed, eval_opts)
      {:ok, %{parsed: parsed, tests_passed: tests_passed, warnings: warnings}, eval_opts}
    end
  end

  @doc """
  Replaces the organization's JSON access policy.

  Options:
    * `:expected_etag` — optional ETag string (from `If-Match`). If provided and
      it does not match the current policy's `etag` under the org lock, returns
      `{:error, :etag_mismatch}`.
  """
  @spec set(term(), Network.t(), String.t(), keyword()) ::
          {:ok, NetworkPolicy.t(), %{tests_passed: non_neg_integer()}}
          | {:error,
             :organization_closed
             | :no_prefix
             | :etag_mismatch
             | {:invalid_policy, [diagnostic()]}
             | term()}
  def set(actor, network, raw_policy, opts \\ [])

  def set(_actor, %Network{closed_at: closed_at}, _raw_policy, _opts) when not is_nil(closed_at),
    do: {:error, :organization_closed}

  def set(_actor, %Network{overlay_prefix: nil}, _raw_policy, _opts),
    do: {:error, :no_prefix}

  def set(actor, %Network{id: org_id} = network, raw_policy, opts) do
    expected_etag = Keyword.get(opts, :expected_etag)

    AfterCommit.transact(fn ->
      with :ok <- lock_org(org_id),
           current = get(org_id),
           :ok <- check_etag(current, expected_etag),
           {:ok, %{parsed: parsed, tests_passed: tests_passed, warnings: warnings}, _eval_opts} <-
             check(network, raw_policy),
           etag = compute_etag(raw_policy),
           next_rev = current.revision + 1,
           event = %{
             kind: "policy_set",
             payload: %{
               "raw_policy" => raw_policy,
               "parsed_policy" => parsed,
               "etag" => etag,
               "revision" => next_rev
             }
           },
           {:ok, _appended, policy} <-
             Ledger.append_now_projected(
               Repo,
               NetworkPolicyEvent.ledger_spec(),
               org_id,
               actor,
               [event],
               organization_id: org_id
             ),
           {:ok, _renders} <- RenderWorker.enqueue_organization(org_id) do
        ResourceChanges.announce(org_id, "network_policies", nil)
        {:ok, {policy, tests_passed, warnings}}
      end
    end)
    |> case do
      {:ok, {policy, tests_passed, warnings}} ->
        OrgLinks.sync_provider(actor, org_id)
        {:ok, policy, %{tests_passed: tests_passed, warnings: warnings}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Clears the organization's JSON access policy (reverts to default-deny plus
  live `reach_grants`).
  """
  @spec clear(term(), Network.t(), keyword()) ::
          {:ok, NetworkPolicy.t()} | {:error, :organization_closed | :etag_mismatch | term()}
  def clear(actor, network, opts \\ [])

  def clear(_actor, %Network{closed_at: closed_at}, _opts) when not is_nil(closed_at),
    do: {:error, :organization_closed}

  def clear(actor, %Network{id: org_id}, opts) do
    expected_etag = Keyword.get(opts, :expected_etag)

    AfterCommit.transact(fn ->
      with :ok <- lock_org(org_id),
           current = get(org_id),
           :ok <- check_etag(current, expected_etag) do
        if is_nil(current.raw_policy) do
          {:ok, current}
        else
          event = %{
            kind: "policy_cleared",
            payload: %{"revision" => current.revision + 1}
          }

          with {:ok, _appended, policy} <-
                 Ledger.append_now_projected(
                   Repo,
                   NetworkPolicyEvent.ledger_spec(),
                   org_id,
                   actor,
                   [event],
                   organization_id: org_id
                 ),
               {:ok, _renders} <- RenderWorker.enqueue_organization(org_id) do
            ResourceChanges.announce(org_id, "network_policies", nil)
            {:ok, policy}
          end
        end
      end
    end)
    |> case do
      {:ok, policy} ->
        OrgLinks.sync_provider(actor, org_id)
        {:ok, policy}

      error ->
        error
    end
  end

  @doc """
  Checks whether `tags` are allowed to be assigned in `org_id` under its
  current policy's `tagOwners` (if the org has a policy with `tagOwners`).
  Clearing tags (`[]`) is always permitted.
  """
  @spec check_tag_owners(Ecto.UUID.t(), term(), [String.t()]) :: :ok | {:error, :tag_not_allowed}
  def check_tag_owners(_org_id, _actor, []), do: :ok

  def check_tag_owners(org_id, actor, tags) when is_list(tags) do
    case get(org_id) do
      %NetworkPolicy{parsed_policy: %{"tagOwners" => tag_owners} = policy}
      when map_size(tag_owners) > 0 ->
        if Enum.all?(tags, &tag_owned_by?(tag_owners, policy, &1, actor)) do
          :ok
        else
          {:error, :tag_not_allowed}
        end

      _no_tag_owners ->
        :ok
    end
  end

  defp tag_owned_by?(tag_owners, policy, tag, actor) do
    case Map.get(tag_owners, tag) do
      nil ->
        false

      owners ->
        actor_kind = Map.get(actor, :kind)

        cond do
          actor_kind in ["system", :system] ->
            true

          "*" in owners ->
            true

          true ->
            actor_id = Map.get(actor, :id)
            actor_handle = actor_id && user_handle(actor_id)
            groups = Map.get(policy, "groups", %{})

            Enum.any?(owners, fn
              "user:" <> uid -> uid == actor_id
              "group:" <> _ = grp -> member_of_group?(groups[grp] || [], actor_id, actor_handle)
              handle -> actor_handle != nil and String.downcase(handle) == actor_handle
            end)
        end
    end
  end

  defp member_of_group?(members, actor_id, actor_handle) do
    Enum.any?(members, fn
      "user:" <> uid -> uid == actor_id
      handle -> actor_handle != nil and String.downcase(handle) == actor_handle
    end)
  end

  defp user_handle(user_id) do
    case Repo.get(Subject, user_id) do
      %Subject{handle: h} when is_binary(h) -> String.downcase(h)
      _ -> nil
    end
  end

  @doc """
  Loads `%{node_id => %{user_id: uuid | nil, handle: String.t() | nil}}` for
  all live claims in the given organization.
  """
  @spec claims_with_handles(Ecto.UUID.t()) :: %{Ecto.UUID.t() => map()}
  def claims_with_handles(org_id) when is_binary(org_id) do
    from(claim in subquery(NodeClaims.live_in(org_id)),
      left_join: user in Subject,
      on: user.id == claim.user_id,
      select: {claim.node_id, %{user_id: claim.user_id, handle: user.handle}}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc false
  @spec project(Ecto.Repo.t(), Ecto.UUID.t()) :: {:ok, NetworkPolicy.t()} | {:error, term()}
  def project(repo, org_id) do
    state =
      NetworkPolicyEvent.ledger_spec()
      |> Ledger.stream(org_id, repo, organization_id: org_id)
      |> NetworkPolicyReducer.reduce()

    attrs = %{
      organization_id: org_id,
      raw_policy: state.raw_policy,
      parsed_policy: state.parsed_policy,
      etag: state.etag,
      revision: state.revision
    }

    policy = repo.get_by(NetworkPolicy, organization_id: org_id) || %NetworkPolicy{}

    policy
    |> NetworkPolicy.changeset(attrs)
    |> repo.insert_or_update()
  end

  @doc "Computes the canonical SHA-256 hex ETag for a raw policy document."
  @spec compute_etag(String.t()) :: String.t()
  def compute_etag(raw_policy) when is_binary(raw_policy) do
    :crypto.hash(:sha256, raw_policy) |> Base.encode16(case: :lower)
  end

  defp lock_org(org_id) do
    Ledger.lock_now(NetworkPolicyEvent.ledger_spec(), org_id, Repo, organization_id: org_id)
  end

  defp check_etag(_current, nil), do: :ok
  defp check_etag(%NetworkPolicy{etag: etag}, etag), do: :ok
  defp check_etag(_current, _other), do: {:error, :etag_mismatch}

  defp wrap_diagnostics({:ok, _} = ok), do: ok
  defp wrap_diagnostics({:error, diagnostics}), do: {:error, {:invalid_policy, diagnostics}}

  defp load_eval_opts(%Network{id: org_id}) do
    grants =
      NodeGrant
      |> where([g], g.organization_id == ^org_id and g.status == :active)
      |> preload(:organization)
      |> Repo.all()

    services =
      NodeService
      |> where([s], s.organization_id == ^org_id)
      |> where(^NodeService.read_by_policy())
      |> Repo.all()

    claims = claims_with_handles(org_id)

    subjects_by_handle =
      from(m in Membership,
        join: u in Subject,
        on: u.id == m.user_id,
        where: m.organization_id == ^org_id and is_nil(m.ended_at) and is_nil(u.removed_at),
        where: not is_nil(u.handle),
        select: {u.handle, u}
      )
      |> Repo.all()
      |> Map.new(fn {handle, u} -> {String.downcase(handle), u} end)

    link_ctx = OrgLinks.consumer_link_context(org_id)

    %{
      grants: grants,
      services: services,
      claims: claims,
      subjects_by_handle: subjects_by_handle,
      links_by_id: link_ctx.links_by_id,
      link_ceilings: link_ctx.link_ceilings,
      active_import_slugs: link_ctx.provider_slugs,
      active_export_slugs: OrgLinks.active_export_slugs(org_id)
    }
  end
end
