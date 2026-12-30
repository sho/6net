defmodule Sixnet.Overlay.Policies do
  @moduledoc """
  The only writer of `network_policies`.

  Manages an organization's Tailscale-style HuJSON access control policy via the
  append-only `Sixnet.Overlay.NetworkPolicyEvent` ledger. Every write parses
  HuJSON, validates against the network's `/80` prefix, and executes inline
  `tests`, and then takes the organization's ledger lock, checks optimistic
  concurrency (`If-Match` / `:expected_etag`) under it, appends the event,
  enqueues renders for every node in the organization, and announces the change
  on the tenant events feed.
  """

  import Ecto.Query

  alias Sixnet.AfterCommit
  alias Sixnet.Ledger
  alias Sixnet.Overlay.ClaimExpiry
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
  alias Sixnet.Snapshot
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject

  @typedoc """
  Why a policy is refused. `:code` says what kind of reason it is:

    * `too_large` — it holds more than a policy may (`Sixnet.Overlay.Policy.Limits`);
    * `tests_out_of_time` — its tests did not finish in their time
      (`Sixnet.Overlay.Policy.Tester`), and it may be sent again as it is;
    * `test_failed` — it can be read, and one of its tests does not hold;
    * `invalid` — any other fault in the document.
  """
  @type diagnostic :: %{path: String.t(), message: String.t(), code: String.t()}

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
  does. Both are with the organization's gateway's listener approved, as in a
  render: a network whose listener is declared and not approved has no node
  rendered until it is, so the report says what its first render gives and not
  what `*` would reach at a node no release ever rendered it reaching. `opened`
  is the difference the other way: the rule only takes away, so anything in it
  is a fault in the rule and a reason not to deploy.

  A device whose claim has lapsed counts as there, which a render leaves out. An
  edge of its that the rule takes away does not come back when the claim is
  renewed.

  A stored policy the compiler raises on is not a reason to say nothing of the
  others: it is in `unread`, with what was raised.
  """
  @spec gateway_report() :: %{
          read: non_neg_integer(),
          organizations: [gateway_report()],
          unread: [unread()]
        }
  def gateway_report do
    stored = stored_policies()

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
    loaded = as_it_stands(network)
    listener = Enum.find(loaded.services, &(&1.kind == :gateway and &1.status != :removed))

    # This report is of the gateway alone. What a policy is not given at a
    # machine of the platform's that is not the gateway is the other report's
    # (`platform_machine_report/0`), so both compilations here know of none.
    opts = %{
      loaded
      | services: Enum.map(loaded.services, &as_rendered/1),
        platform_machines: MapSet.new()
    }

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
  The edges a network's stored policy opens to these addresses, each a
  `/128` as an edge names it: none for a network with no policy. `:unread` for
  a stored policy the compiler could not take. Reads only.

  A device whose claim has lapsed counts as there, at either end, as in the
  reports above: this is for one that tells a tenant which edges a change ends
  (`Sixnet.Overlay.OrgLinks.hand_overs/0`).
  """
  @spec edges_to(Network.t(), [String.t()]) :: {:ok, [Compiler.edge()]} | :unread
  def edges_to(%Network{id: org_id} = network, cidrs) do
    case get(org_id) do
      %NetworkPolicy{parsed_policy: %{} = parsed} ->
        edges = parsed |> Compiler.compile(as_it_stands(network)) |> Enum.uniq()
        {:ok, Enum.filter(edges, &(elem(&1, 1) in cidrs))}

      _no_policy ->
        {:ok, []}
    end
  rescue
    _raised -> :unread
  end

  # Every open network's stored policy that there is an address to compile
  # against, in the order the reports print them.
  defp stored_policies do
    from(policy in NetworkPolicy,
      join: network in Network,
      on: network.id == policy.organization_id,
      where: not is_nil(policy.parsed_policy) and is_nil(network.closed_at),
      where: not is_nil(network.overlay_prefix),
      order_by: [network.tenant_id, network.slug, network.id],
      select: {network, policy}
    )
    |> Repo.all()
  end

  @typedoc """
  What a stored policy has to do with a machine of the platform's that has a
  place in its organization and is not its gateway: the machines, the entries
  that name one as a destination and as a source, every edge the rule takes
  from the policy at such a machine and from one, and two lists there should
  be nothing in: an edge the rule takes away that is neither (`elsewhere`),
  and an edge there is only with the rule (`opened`).
  """
  @type machine_report :: %{
          network: Network.t(),
          revision: non_neg_integer(),
          machines: [Compiler.machine()],
          destinations: [Compiler.machine_naming()],
          sources: [Compiler.machine_naming()],
          at_machine: [Compiler.edge()],
          from_machine: [Compiler.edge()],
          elsewhere: [Compiler.edge()],
          opened: [Compiler.edge()]
        }

  @doc """
  What giving nothing to a machine of the platform's that is not the gateway
  takes from the policies that are stored: one entry for each open
  organization whose policy names such a machine or loses an edge, and how
  many policies were read. It writes nothing.

  Such a machine is the gateway's old node part way through a move, so in an
  installation with no move part done there is no entry.

  The difference is of two compilations of the stored policy: one that is
  told of no such machine, and one that is told of each. An edge is lost `at_machine` where it ends at
  such a machine, and `from_machine` where it starts at one and ends
  elsewhere. The rule takes those away and nothing else, so anything in
  `elsewhere` or in `opened` is a fault in it and a reason not to deploy.

  With `moved: true` it answers the question before a move of the gateway and
  not after a deploy: what each stored policy would lose if its
  organization's gateway were moved to another node now. The two compilations
  are then of the organization as it is today, and with its gateway's listener
  removed, which leaves the node it is on a machine of the platform's that is
  not the gateway. `machines` is that node alone, and the entries are the ones
  that name it. The node the gateway moves to has no
  address in the organization until it is placed, so what a range would give
  it there is not in the report.

  Either way a device whose claim has lapsed counts as there, as it does for
  `gateway_report/0`.
  """
  @spec platform_machine_report(moved: boolean()) :: %{
          read: non_neg_integer(),
          organizations: [machine_report()],
          unread: [unread()]
        }
  def platform_machine_report(opts \\ []) do
    moved? = Keyword.get(opts, :moved, false)
    stored = stored_policies()

    {unread, reports} =
      stored
      |> Enum.map(fn {network, policy} -> machine_report(network, policy, moved?) end)
      |> Enum.split_with(&Map.has_key?(&1, :error))

    %{
      read: length(stored),
      unread: unread,
      organizations:
        Enum.reject(
          reports,
          &(&1.destinations == [] and &1.sources == [] and &1.at_machine == [] and
              &1.from_machine == [] and &1.elsewhere == [] and &1.opened == [])
        )
    }
  end

  defp machine_report(%Network{} = network, %NetworkPolicy{} = policy, moved?) do
    loaded = as_it_stands(network)

    # The compiler's facts before and after what the report is of: the rule
    # itself, or a move of the gateway under the rule.
    {was, opts} =
      if moved? do
        rendered = %{loaded | services: Enum.map(loaded.services, &as_rendered/1)}
        {rendered, %{loaded | services: Enum.map(loaded.services, &as_moved/1)}}
      else
        {%{loaded | platform_machines: MapSet.new()}, loaded}
      end

    # The machines the second compilation knows of and the first does not:
    # every one for the rule, and for a move the gateway's node alone, even
    # where an earlier move left another.
    machines = Compiler.machines_beside_the_gateway(opts) -- machines_known(was, moved?)
    at = MapSet.new(machines, & &1.cidr)

    now = policy.parsed_policy |> Compiler.compile(opts) |> Enum.uniq()
    before = policy.parsed_policy |> Compiler.compile(was) |> Enum.uniq()

    named =
      policy.parsed_policy
      |> Compiler.naming_platform_machines(opts)
      |> naming_the_moved(policy.parsed_policy, was, moved?)

    closed = before -- now
    {at_machine, others} = Enum.split_with(closed, &MapSet.member?(at, elem(&1, 1)))
    {from_machine, elsewhere} = Enum.split_with(others, &MapSet.member?(at, elem(&1, 0)))

    %{
      network: network,
      revision: policy.revision,
      machines: machines,
      destinations: Enum.filter(named, &(&1.side == :dst)),
      sources: Enum.filter(named, &(&1.side == :src)),
      at_machine: at_machine,
      from_machine: from_machine,
      elsewhere: elsewhere,
      opened: now -- before
    }
  rescue
    error ->
      [said | _rest] = error |> Exception.message() |> String.split("\n")
      %{network: network, revision: policy.revision, error: said}
  end

  # The gateway's listener as a move leaves it on the node it moves from.
  defp as_moved(%NodeService{kind: :gateway} = listener), do: %{listener | status: :removed}
  defp as_moved(service), do: service

  defp machines_known(_was, false), do: []
  defp machines_known(was, true), do: Compiler.machines_beside_the_gateway(was)

  # Of the entries that would name a machine once the gateway is moved, the
  # ones that name the gateway now.
  defp naming_the_moved(named, _policy, _was, false), do: named

  defp naming_the_moved(named, policy, was, true) do
    gateway = MapSet.new(Compiler.naming_the_gateway(policy, was), & &1.path)
    Enum.filter(named, &MapSet.member?(gateway, &1.path))
  end

  @doc """
  Validates a raw HuJSON policy string against the network's `/80` prefix and
  runs its inline `tests` without persisting anything.

  The tests have the time a save's have (`Sixnet.Overlay.Policy.Tester`). The
  count of every edge comes after them and is not in it. `opts`:
    * `:clock` — what the tests' time is told by, as the tester takes it.
  """
  @spec validate(Network.t(), String.t(), keyword()) ::
          {:ok,
           %{
             parsed: map(),
             tests_passed: non_neg_integer(),
             compiled_rules: non_neg_integer(),
             warnings: [Warnings.warning()]
           }}
          | {:error, :no_prefix | {:invalid_policy, [diagnostic()]}}
  def validate(network, raw_policy, opts \\ [])

  def validate(%Network{overlay_prefix: nil}, _raw_policy, _opts), do: {:error, :no_prefix}

  def validate(%Network{} = network, raw_policy, opts) do
    with {:ok, checked, read} <- check(network, raw_policy, opts) do
      {:ok, Map.put(checked, :compiled_rules, Compiler.count(checked.parsed, read))}
    end
  end

  # Whether a policy can be saved, and what a save answers with: it parses, it
  # is valid, its tests pass, and these are its warnings. A save needs this
  # and no count of its edges: `validate/3` counts them, for whoever asks
  # without saving. Neither builds one.
  #
  # The tests' time starts here, before the document is read. The network is
  # read once, and the transaction it is read in is over before the tests
  # start, so what follows holds no connection and no lock, however long it
  # takes. What it finds is of that moment.
  defp check(%Network{} = network, raw_policy, opts) do
    clock = Keyword.get(opts, :clock, &Tester.clock/0)
    started_at = clock.()

    with {:ok, decoded} <- wrap_diagnostics(HuJSON.parse(raw_policy)),
         {:ok, parsed} <- wrap_diagnostics(Validator.validate(decoded, network.overlay_prefix)),
         read = read(network, parsed),
         test_opts = Map.merge(read, %{clock: clock, started_at: started_at}),
         {:ok, tests_passed} <- wrap_diagnostics(Tester.run(parsed, network, test_opts)) do
      warnings = Warnings.check(parsed, read)
      {:ok, %{parsed: parsed, tests_passed: tests_passed, warnings: warnings}, read}
    end
  end

  # What a policy is checked against, all of one moment. A place whose claim has
  # lapsed is among the grants and inactive, as a render reads it. Whether one
  # has is asked here and nowhere after, so the tests, the warnings and the
  # count of the edges are of the same devices.
  #
  # The clock is read before that moment, as a render reads it before its own
  # (`Sixnet.Overlay.Render.Store.locked_snapshot/1`): a claim renewed after the
  # moment is read with the expiry it had, which a later clock could be past.
  # The first statement of the transaction fixes the moment, one that asks only
  # the time included, so it is asked outside it.
  defp read(network, parsed) do
    now = ClaimExpiry.clock()

    {:ok, read} =
      Snapshot.transact(fn ->
        read = eval_opts(network, network |> active_places() |> ClaimExpiry.view(now))
        {:ok, Map.put(read, :link_places, link_places(network, parsed))}
      end)

    read
  end

  @doc """
  Replaces the organization's JSON access policy.

  Options:
    * `:expected_etag` — optional ETag string (from `If-Match`). If provided and
      it does not match the current policy's `etag`, returns
      `{:error, :etag_mismatch}`. It is looked at first, so that nothing is
      checked for a save that is already too late, and again under the
      organization's lock, which is what decides.
    * `:clock` — what the tests' time is told by, as
      `Sixnet.Overlay.Policy.Tester` takes it.
    * `:record` — called with what this answers, the policy and what its check
      found, as the last thing in the transaction that writes the policy.
      Anything but `:ok` is the save's answer, and nothing is written.

  The policy is checked, its tests run and its warnings found before the
  organization's policy lock is taken, and outside any transaction. So nobody
  who needs that lock, a revocation of a device among them, waits for a
  policy's tests. Call it in no transaction: it would be held open for them.

  What the tests and the warnings say is of the organization as it was read
  before they ran, and they are not run again under the lock. A device that
  joins, leaves or changes its tags in between, a link or a gateway that does,
  changes nothing about the save: the policy is written, and rendered of the
  organization as it is then. What makes a document a policy does not change
  in between, for it hangs on the document and the network's prefix alone.
  Three things are looked at again under the lock: that the organization is
  there, that it is still open, and `:expected_etag`. Without the last, two
  saves that overlap are both written, and the one that takes the lock last is
  the policy in force.

  A save that has committed is whole, whatever becomes of the process. The
  nodes of the organizations this one exports to are queued with its own, since
  the ports an export allows are in what they are given, and each node once. The
  guests are made and ended after it, in transactions of their own that queue
  what each changes, and by the next `Sixnet.Overlay.OrgLinks.sweep/2` where
  that did not run.
  """
  @spec set(term(), Network.t(), String.t(), keyword()) ::
          {:ok, NetworkPolicy.t(), %{tests_passed: non_neg_integer()}}
          | {:error,
             :organization_closed
             | :no_prefix
             | :not_found
             | :etag_mismatch
             | {:invalid_policy, [diagnostic()]}
             | term()}
  def set(actor, network, raw_policy, opts \\ [])

  def set(_actor, %Network{closed_at: closed_at}, _raw_policy, _opts) when not is_nil(closed_at),
    do: {:error, :organization_closed}

  def set(_actor, %Network{overlay_prefix: nil}, _raw_policy, _opts),
    do: {:error, :no_prefix}

  def set(actor, %Network{id: org_id} = network, raw_policy, opts) do
    with :ok <- still_expected(org_id, opts[:expected_etag]),
         {:ok, checked, _read} <- check(network, raw_policy, opts),
         {parsed, said} = Map.pop!(checked, :parsed),
         {:ok, policy} <- write(actor, org_id, raw_policy, parsed, said, opts) do
      OrgLinks.sync_guests(actor, org_id)
      {:ok, policy, said}
    end
  end

  # The policy that is there now, and nothing kept from changing.
  defp still_expected(_org_id, nil), do: :ok
  defp still_expected(org_id, expected), do: org_id |> get() |> check_etag(expected)

  # All a save does with the organization's lock.
  defp write(actor, org_id, raw_policy, parsed, said, opts) do
    record = Keyword.get(opts, :record, fn _policy, _said -> :ok end)

    AfterCommit.transact(fn ->
      with :ok <- lock_org(org_id),
           :ok <- still_open(org_id),
           current = get(org_id),
           :ok <- check_etag(current, opts[:expected_etag]),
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
           {:ok, _renders} <- RenderWorker.enqueue_organization(org_id),
           {:ok, _far_ends} <- OrgLinks.enqueue_consumers(org_id),
           :ok <- ResourceChanges.announce(org_id, "network_policies", nil),
           :ok <- record.(policy, said) do
        {:ok, policy}
      end
    end)
  end

  # It was open when it was asked for, and its tests may have taken seconds.
  defp still_open(org_id) do
    case Repo.get(Network, org_id) do
      %Network{closed_at: nil} -> :ok
      %Network{} -> {:error, :organization_closed}
      nil -> {:error, :not_found}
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

  @doc """
  The nodes with a place in each of `org_ids` that are machines of the
  platform's: `%{org_id => MapSet.t(node_id)}`, with a set for every id asked
  for. One query.

  This is what `Sixnet.Overlay.Policy.Compiler.compile/2` takes as
  `:platform_machines`: an organization's policy opens nothing at one of
  these, and nothing from one that is not its gateway. Which nodes they are
  is `Sixnet.Overlay.NodeClaims.of_platform_machines/0`, the rule that says
  which listener is a gateway, so the two cannot disagree about a node.

  The platform's own organization is given an empty set. Its machines are its
  own devices, and its own policy opens them.
  """
  @spec platform_machines([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => MapSet.t(Ecto.UUID.t())}
  def platform_machines(org_ids) when is_list(org_ids) do
    tenants = Enum.reject(org_ids, &(&1 == Network.platform_id()))

    placed =
      from(claim in NodeClaims.of_platform_machines(),
        join: grant in NodeGrant,
        on: grant.node_id == claim.node_id,
        where: grant.organization_id in ^tenants and grant.status == :active,
        select: {grant.organization_id, claim.node_id}
      )
      |> Repo.all()
      |> Enum.group_by(fn {org_id, _node_id} -> org_id end, fn {_org_id, node_id} -> node_id end)

    Map.new(org_ids, &{&1, MapSet.new(Map.get(placed, &1, []))})
  end

  @doc "`platform_machines/1` for one organization: the set itself."
  @spec platform_machines_of(Ecto.UUID.t()) :: MapSet.t(Ecto.UUID.t())
  def platform_machines_of(org_id) when is_binary(org_id),
    do: Map.fetch!(platform_machines([org_id]), org_id)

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
  defp wrap_diagnostics({:error, diagnostics}), do: {:error, {:invalid_policy, said(diagnostics)}}

  # What a refusal says: every diagnostic with its `code`, and no more of them
  # than somebody can act on, with how many more there were.
  @most_diagnostics 100

  defp said(diagnostics) do
    case diagnostics
         |> Enum.map(&Map.put_new(&1, :code, "invalid"))
         |> Enum.split(@most_diagnostics) do
      {all, []} ->
        all

      {first, [%{code: code} | _rest] = more} ->
        first ++ [%{path: "$", message: "and #{length(more)} more, not listed", code: code}]
    end
  end

  # Every place a link has made in the organization, one that has ended among
  # them: its address and its name stay its device's, and a policy's tests ask
  # whose they are. Nothing else does, so a policy with no tests reads none.
  defp link_places(_network, %{"tests" => []}), do: []

  defp link_places(%Network{id: org_id}, _policy) do
    NodeGrant
    |> where([g], g.organization_id == ^org_id and not is_nil(g.link_id))
    |> select([g], map(g, [:host_index, :dns_label]))
    |> Repo.all()
  end

  # What a stored policy is read against to say what a deploy or a move ends
  # of it. A device whose claim has lapsed is there: the claim's renewal brings
  # back its place, and not an edge that has gone meanwhile.
  defp as_it_stands(network), do: eval_opts(network, active_places(network))

  defp active_places(%Network{id: org_id}) do
    NodeGrant
    |> where([g], g.organization_id == ^org_id and g.status == :active)
    |> preload(:organization)
    |> Repo.all()
  end

  # What a policy is read against, with these places.
  defp eval_opts(%Network{id: org_id}, grants) do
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
      platform_machines: platform_machines_of(org_id),
      subjects_by_handle: subjects_by_handle,
      links_by_id: link_ctx.links_by_id,
      link_ceilings: link_ctx.link_ceilings,
      active_import_slugs: link_ctx.provider_slugs,
      active_export_slugs: OrgLinks.active_export_slugs(org_id)
    }
  end
end
