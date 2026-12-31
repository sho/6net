defmodule Sixnet.Api.Policy do
  @moduledoc """
  What a tenant may decide about who reaches what in its networks: services,
  reach, refusals and the exit. `Sixnet.Api` says how a tenant's records are
  found and what the actor means.

  A call that asks for what is already so answers it and records nothing.

  A node the tenant has let go of is found and refused, as `:node_not_active`:
  it has no address in the tenant's networks, whoever else still has it.
  """

  alias Sixnet.Actor
  alias Sixnet.Api.Lookup
  alias Sixnet.Api.Params
  alias Sixnet.Overlay
  alias Sixnet.Overlay.FirstClient
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ServiceKind
  alias Sixnet.Overlay.ServiceKinds
  alias Sixnet.Tenants.Tenant

  @type error :: {:error, atom() | {atom(), map()} | Ecto.Changeset.t()}

  @allow_reaches %{"this_machine" => :this_machine, "all_my_machines" => :all_my_machines}

  ## Services

  @doc """
  The network's services, removed ones included; `filters` is `kind`, `state`,
  `node_id` and `desk_machine_id`.
  """
  @spec list_services(Tenant.t(), term(), map()) :: {:ok, [map()]} | error()
  def list_services(tenant, network_id, filters) do
    with {:ok, network} <- Lookup.network(tenant, network_id) do
      {:ok,
       filters["node_id"]
       |> on_node(&Overlay.services_on(network, &1), fn -> services(network) end)
       |> matching(filters, [:kind, :state, :node_id, :desk_machine_id])}
    end
  end

  @spec get_service(Tenant.t(), term(), term()) :: {:ok, map()} | error()
  def get_service(tenant, network_id, id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, id} <- Lookup.uuid(id),
         do: service_view(network, id)
  end

  @doc """
  Says what listens on a port of one of the tenant's nodes: `kind`, and for a
  `db` or `preview` the `destination` it forwards to, as `host:port`. It
  carries nothing until it is approved.

  A Desk's door says more about itself:

    * `desk_machine_id` is the install that opened it, in the client's own ids.
      It is kept and not looked up. A live door another install declares is that
      install's from then on, and waits for approval again. No other kind
      takes one.
    * `rekind: true` lets the port's withdrawn service become this kind.
    * `approve` approves it in the same transaction: `true`, or `"desk_door"`
      for a `desk` alone.

  A `gateway`, `vmrunner` or `site_runtime` is not a client's to declare:
  `{:error, :server_only}`. See `Sixnet.Overlay.put_service/5`.

  ## A kind of the tenant's own

  Where a deployment lets tenants define kinds
  (`Sixnet.Overlay.ServiceKinds`), `kind` may be a word this tenant has
  defined. The service is then answered as any other, with that word as its
  `kind`, and carries the definition's `reach` and `carry` from its `declared`
  event on. `approve: true` approves it in the same call, whatever its reach.

  Such a kind has no destination, no install and no word of its own for
  approval: a `destination`, a `desk_machine_id` and `approve: "desk_door"`
  are each `{:error, :invalid}`. `rekind: true` lets the port's withdrawn
  service become this kind, as it does for one of the nine. Where the
  definition names a port, any other port is `{:error, :kind_port}`. A retired
  kind takes no new service, `{:error, :kind_retired}`, with `rekind` or
  without; a service of it that stands on the port is answered as it is. It is
  declared only where the kind among the nine with its reach may be
  (`Sixnet.Overlay.ServiceKind.twin/1`, `Sixnet.Overlay.Services.declare/3`).

  A word that is neither one of the nine nor a kind this tenant has defined is
  `{:error, :invalid}`, as every such word is where the setting is off. It is
  held to the form of a name before any table is asked.
  """
  @spec put_service(Tenant.t(), Actor.t(), term(), term(), term(), map()) ::
          {:ok, map()} | error()
  def put_service(tenant, actor, network_id, node_id, port, attrs) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, node} <- Lookup.past_node(tenant, network, node_id),
         {:ok, port} <- port(port),
         {:ok, kind, definition} <- kind(tenant, attrs["kind"]),
         :ok <- on_its_port(definition, port),
         {:ok, destination} <- destination(kind, attrs["destination"]),
         {:ok, install} <- install(kind, attrs["desk_machine_id"]),
         {:ok, rekind} <- rekind(attrs["rekind"]),
         {:ok, approve} <- approve_at_once(kind, attrs),
         {:ok, service} <-
           Overlay.put_service(
             in_network(actor, network),
             network,
             node,
             defined(
               %{kind: kind, port: port, destination: destination, desk_machine_id: install},
               definition
             ),
             rekind ++ approve
           ) do
      service_view(network, service.id)
    end
  end

  # One of the nine, or the tenant's own definition of the word.
  defp kind(tenant, word) do
    case Kinds.fetch(word) do
      {:ok, kind} ->
        {:ok, kind, nil}

      :error ->
        case ServiceKinds.for_service(tenant, word) do
          {:ok, %ServiceKind{name: name} = definition} -> {:ok, name, definition}
          :error -> {:error, :invalid}
        end
    end
  end

  # The kind's one port, where its definition names one.
  defp on_its_port(%ServiceKind{port: fixed}, port) when not is_nil(fixed) and fixed != port,
    do: {:error, :kind_port}

  defp on_its_port(_definition, _port), do: :ok

  # The definition goes with the declaration, which copies its answers.
  defp defined(attrs, nil), do: attrs
  defp defined(attrs, %ServiceKind{} = definition), do: Map.put(attrs, :definition, definition)

  # Only a Desk core's door names an install (`Sixnet.Overlay.FirstClient`).
  defp install(_kind, nil), do: {:ok, nil}

  defp install(kind, id),
    do: if(FirstClient.names_install?(kind), do: Params.uuid(id), else: {:error, :invalid})

  # Whichever kind this is, one of the nine or the tenant's own.
  defp rekind(asked) do
    with {:ok, rekind?} <- Params.flag(asked),
         do: {:ok, if(rekind?, do: [rekind: :listener], else: [])}
  end

  # A Desk core's door, asked with the door's own word, first
  # (`Sixnet.Overlay.FirstClient`).
  defp approve_at_once(kind, attrs) do
    case FirstClient.approval_word(kind, attrs["approve"]) do
      {:ok, for_its_owner} -> {:ok, [approve: Params.reason(attrs, for_its_owner)]}
      :error -> approve_flag(attrs)
    end
  end

  defp approve_flag(attrs) do
    with {:ok, approve?} <- Params.flag(attrs["approve"]),
         do: {:ok, if(approve?, do: [approve: reason(attrs, "approved")], else: [])}
  end

  @spec approve_service(Tenant.t(), Actor.t(), term(), term(), map()) :: {:ok, map()} | error()
  def approve_service(tenant, actor, network_id, id, attrs) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, service} <- Lookup.service(tenant, network, id),
         {:ok, service} <- approve(in_network(actor, network), service, attrs) do
      service_view(network, service.id)
    end
  end

  defp approve(_actor, %NodeService{status: :approved} = service, _attrs), do: {:ok, service}

  defp approve(actor, service, attrs),
    do: Overlay.approve_service(actor, service, reason(attrs, "approved"))

  @doc "Withdraws a service, and with it every path to it and the exit if it was selected."
  @spec remove_service(Tenant.t(), Actor.t(), term(), term(), map()) :: {:ok, map()} | error()
  def remove_service(tenant, actor, network_id, id, attrs) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, service} <- Lookup.service(tenant, network, id),
         {:ok, service} <- remove(in_network(actor, network), service, attrs) do
      service_view(network, service.id)
    end
  end

  defp remove(_actor, %NodeService{status: :removed} = service, _attrs), do: {:ok, service}

  defp remove(actor, service, attrs),
    do: Overlay.remove_service(actor, service, reason(attrs, "removed"))

  @doc """
  What the tenant asks the gateway with for one connection to a service on one
  of its nodes. Only a service the network's gateway has a live path to:
  anything else is
  `{:error, :not_leasable}`, which the gateway would also refuse. A
  `site_runtime` service is leasable only while `site_runtime/2` answers it, so
  a removed computer gets no more connections.
  """
  @spec lease_request(Tenant.t(), term(), term()) :: {:ok, map()} | error()
  def lease_request(tenant, network_id, id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, service} <- Lookup.service(tenant, network, id),
         :ok <- open(network),
         :ok <- leasable(network, service) do
      Overlay.gateway_lease_request(service.id)
    end
  end

  defp open(%{closed_at: nil}), do: :ok
  defp open(_closed), do: {:error, :organization_closed}

  # The gateway is the network's own. In a move of the gateway the
  # installation's is another node until the network is moved, and the network
  # is served by the one it has.
  defp leasable(network, service) do
    with :ok <- still_dedicated(network, service),
         %NodeService{node_id: gateway_id} <- Grants.gateway_service(network.id),
         {:allowed, _path} <- Overlay.check(network, gateway_id, service.node_id, service.port) do
      :ok
    else
      _no_gateway_or_path -> {:error, :not_leasable}
    end
  end

  # The service placed on the network's Sites computer is leased only while it
  # is still that computer's (`Sixnet.Overlay.FirstClient`).
  defp still_dedicated(network, %NodeService{id: id} = service) do
    if FirstClient.placed?(service),
      do: with({:ok, %NodeService{id: ^id}} <- Overlay.site_runtime_service(network.id), do: :ok),
      else: :ok
  end

  @doc """
  Places the `site_runtime` service on the network's dedicated Sites computer,
  approved, with the gateway's path to it. The caller names only the network:
  which node, and that it may, are read from the computer the tenant made with
  `purpose: "site_runtime"`. Until that computer's node has joined it is
  `{:error, :starting}`. See `Sixnet.Overlay.place_site_runtime/2`.
  """
  @spec place_site_runtime(Tenant.t(), Actor.t(), term()) :: {:ok, map()} | error()
  def place_site_runtime(tenant, actor, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         :ok <- open(network),
         {:ok, service} <- Overlay.place_site_runtime(network.id, in_network(actor, network)) do
      service_view(network, service.id)
    end
  end

  @doc "The network's Sites service, while the gateway can reach it."
  @spec site_runtime(Tenant.t(), term()) :: {:ok, map()} | error()
  def site_runtime(tenant, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         :ok <- open(network),
         {:ok, service} <- Overlay.site_runtime_service(network.id) do
      service_view(network, service.id)
    end
  end

  defp services(network), do: Overlay.services(network).services

  defp service_view(network, id), do: find(services(network), &(&1.id == id))

  ## Reach

  @doc """
  Every path in the network, ended ones included; `filters` is `status`,
  `basis`, `basis_ref`, `service_id`, `from_node_id` and `node_id`, which
  matches either end.
  """
  @spec list_reach(Tenant.t(), term(), map()) :: {:ok, [map()]} | error()
  def list_reach(tenant, network_id, filters) do
    with {:ok, network} <- Lookup.network(tenant, network_id) do
      {:ok,
       filters["node_id"]
       |> on_node(&Overlay.paths_of(network, &1), fn -> Overlay.paths(network) end)
       |> matching(filters, [:status, :basis, :basis_ref])
       |> Enum.filter(fn path ->
         filters["service_id"] in [nil, path.service.id] and
           filters["from_node_id"] in [nil, path.grantee.node_id] and
           filters["node_id"] in [nil, path.service.node_id, path.grantee.node_id]
       end)}
    end
  end

  @spec get_reach(Tenant.t(), term(), term()) :: {:ok, map()} | error()
  def get_reach(tenant, network_id, id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, id} <- Lookup.uuid(id),
         do: path_view(network, id)
  end

  @doc """
  Opens a path from one of the tenant's nodes to a service.

  `basis` is `explicit` if absent: until `expires_at`, which is required and in
  the future. See `Sixnet.Overlay.open_reach/5`.

  `machine_operator` has no expiry, so `expires_at` must be absent or null, and
  `basis_ref` is required: the client's own id for the decision, a UUID, which
  finds the path again when that decision ends. See
  `Sixnet.Overlay.open_operator_reach/5`.

  No other basis is a client's to name.
  """
  @spec grant_reach(Tenant.t(), Actor.t(), term(), map()) ::
          {:ok, {:opened | :exists, map()}} | error()
  def grant_reach(tenant, actor, network_id, attrs) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, node} <- Lookup.past_node(tenant, network, attrs["node_id"]),
         {:ok, service_id} <- Lookup.uuid(attrs["service_id"]),
         {:ok, basis} <- basis(attrs),
         {:ok, {outcome, path}} <-
           open_reach(basis, in_network(actor, network), network, node, service_id),
         {:ok, view} <- path_view(network, path.id) do
      {:ok, {outcome, view}}
    end
  end

  defp open_reach({:explicit, expires_at}, actor, network, node, service_id),
    do: Overlay.open_reach(actor, network, node, service_id, expires_at)

  defp open_reach({:machine_operator, ref}, actor, network, node, service_id),
    do: Overlay.open_operator_reach(actor, network, node, service_id, ref)

  defp basis(%{"basis" => "machine_operator"} = attrs) do
    with {:ok, nil} <- {:ok, attrs["expires_at"]},
         {:ok, ref} <- basis_ref(attrs["basis_ref"]) do
      {:ok, {:machine_operator, ref}}
    else
      {:ok, _an_expiry} -> {:error, :invalid}
      {:error, reason} -> {:error, reason}
    end
  end

  # A path kept without the reference its caller named could not be found by it.
  defp basis(%{"basis_ref" => ref}) when not is_nil(ref), do: {:error, :invalid}

  defp basis(attrs) do
    with true <- attrs["basis"] in [nil, "explicit"] || {:error, :invalid},
         {:ok, expires_at} <- future(attrs["expires_at"]),
         do: {:ok, {:explicit, expires_at}}
  end

  defp basis_ref(missing) when missing in [nil, ""], do: {:error, :basis_ref_required}
  defp basis_ref(ref), do: Params.uuid(ref)

  @spec revoke_reach(Tenant.t(), Actor.t(), term(), term(), map()) :: {:ok, map()} | error()
  def revoke_reach(tenant, actor, network_id, id, attrs) do
    end_path(
      tenant,
      actor,
      network_id,
      id,
      &Overlay.revoke_reach(&1, &2, reason(attrs, "revoked"))
    )
  end

  @doc "Ends a path now, recorded as having reached its expiry and not as revoked."
  @spec expire_reach(Tenant.t(), Actor.t(), term(), term(), map()) :: {:ok, map()} | error()
  def expire_reach(tenant, actor, network_id, id, attrs) do
    end_path(
      tenant,
      actor,
      network_id,
      id,
      &Overlay.expire_reach(&1, &2, reason(attrs, "expired"))
    )
  end

  defp end_path(tenant, actor, network_id, id, fun) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, path} <- Lookup.path(network, id),
         {:ok, path} <- end_active(in_network(actor, network), path, fun) do
      path_view(network, path.id)
    end
  end

  defp end_active(_actor, %ReachGrant{status: status} = path, _fun) when status != :active,
    do: {:ok, path}

  # The gateway's own paths, which nodes get their settings over. They live as
  # long as the address and the service do, and nothing here could reopen one.
  defp end_active(_actor, %ReachGrant{basis: :platform_default}, _fun),
    do: {:error, :platform_path}

  defp end_active(actor, path, fun), do: fun.(actor, path)

  defp path_view(network, id), do: find(Overlay.paths(network), &(&1.reach_grant_id == id))

  ## Refusals

  # These are a person's: which are listed and which are muted depend on who
  # asks. So the actor must be a live person of this tenant.

  @doc """
  The refused connections the acting person should hear about
  (`Sixnet.Overlay.Refusals.edges/1`). An actor that reads may allow none.
  """
  @spec list_refusals(Tenant.t(), Actor.t(), term()) :: {:ok, [map()]} | error()
  def list_refusals(tenant, actor, network_id) do
    with {:ok, actor} <- acting_person(tenant, actor, network_id),
         {:ok, edges} <- Overlay.refused_edges(actor),
         do: {:ok, Enum.map(edges, &offered(&1, actor))}
  end

  # `can_allow` is whether `allow_refusal/5` is this caller's to make, and an
  # actor that reads makes no call that changes anything.
  defp offered(edge, %Actor{role: :read}), do: %{edge | can_allow: false}
  defp offered(edge, %Actor{}), do: edge

  @doc """
  One refusal with what allowing it needs: what listens on the port, or did,
  the kinds it may be allowed as, and the path that has opened it since. One
  that `list_refusals/3` would never tell the person of is
  `{:error, :not_found}`.
  """
  @spec get_refusal(Tenant.t(), Actor.t(), term(), term()) :: {:ok, map()} | error()
  def get_refusal(tenant, actor, network_id, id) do
    with {:ok, actor} <- acting_person(tenant, actor, network_id),
         {:ok, page} <- Overlay.refusal_page(actor, id),
         do: {:ok, %{page | edge: offered(page.edge, actor)}}
  end

  @doc "Stops listing a refusal to the acting person."
  @spec mute_refusal(Tenant.t(), Actor.t(), term(), term()) :: {:ok, map()} | error()
  def mute_refusal(tenant, actor, network_id, id) do
    with {:ok, actor} <- acting_person(tenant, actor, network_id),
         :ok <- Overlay.mute_refusal(actor, id),
         do: {:ok, %{id: id, muted: true}}
  end

  @doc "Lists a refusal to the acting person again."
  @spec unmute_refusal(Tenant.t(), Actor.t(), term(), term()) :: {:ok, map()} | error()
  def unmute_refusal(tenant, actor, network_id, id) do
    with {:ok, actor} <- acting_person(tenant, actor, network_id),
         :ok <- Overlay.unmute_refusal(actor, id),
         do: {:ok, %{id: id, muted: false}}
  end

  @doc """
  Allows what a refusal names: `reach` is `this_machine`, with an
  `expires_at`, or `all_my_machines`; `kind` is what listens on the port, and
  is one of the nine, never a kind of the tenant's own. See
  `Sixnet.Overlay.allow_refusal/3`.
  """
  @spec allow_refusal(Tenant.t(), Actor.t(), term(), term(), map()) :: {:ok, map()} | error()
  def allow_refusal(tenant, actor, network_id, id, attrs) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, actor} <- acting_person(tenant, actor, network_id),
         {:ok, reach} <- fetch(@allow_reaches, attrs["reach"]),
         {:ok, kind} <- kind(attrs["kind"]),
         {:ok, expires_at} <- optional(attrs["expires_at"], &future/1),
         {:ok, allowed} <-
           Overlay.allow_refusal(actor, id, %{reach: reach, kind: kind, expires_at: expires_at}),
         {:ok, service} <- service_view(network, allowed.service.id) do
      {:ok, %{service: service, opened: allowed.opened}}
    end
  end

  defp acting_person(tenant, actor, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         :ok <- person(tenant, actor),
         do: {:ok, in_network(actor, network)}
  end

  defp person(tenant, %Actor{kind: "user", id: id}) do
    case Lookup.live_person(tenant, id) do
      {:ok, _person} -> :ok
      {:error, :not_found} -> {:error, :person_required}
    end
  end

  defp person(_tenant, %Actor{}), do: {:error, :person_required}

  ## The exit

  @doc "The exits on offer, which is selected, the hosts allowed through it and those it refused."
  @spec exits(Tenant.t(), Actor.t(), term()) :: {:ok, map()} | error()
  def exits(tenant, actor, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, picture} <- Overlay.egress_picture(in_network(actor, network), network),
         {:ok, exit} <- exit_view(in_network(actor, network), network) do
      {:ok, Map.merge(exit, Map.take(picture, [:exits, :refusals]))}
    end
  end

  @doc "Points the network at one approved exit, or at none with `nil`."
  @spec select_exit(Tenant.t(), Actor.t(), term(), term()) :: {:ok, map()} | error()
  def select_exit(tenant, actor, network_id, service_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, service_id} <- exit_id(service_id),
         actor = in_network(actor, network),
         {:ok, exit} <- exit_view(actor, network),
         {:ok, _exit} <- selected(actor, network, exit, service_id) do
      exit_view(actor, network)
    end
  end

  # The exit already named is not written again. A relay on a node that is in
  # the network by a link is refused as it is when it is first named, the
  # stored selection included.
  defp selected(actor, network, %{selected_service_id: service_id} = exit, service_id) do
    with :ok <- Overlay.egress_service_reselectable(actor, network, service_id), do: {:ok, exit}
  end

  defp selected(actor, network, _exit, service_id),
    do: Overlay.select_egress_service(actor, network, service_id)

  defp exit_id(nil), do: {:ok, nil}
  defp exit_id(id), do: Lookup.uuid(id)

  @doc "Replaces the hosts allowed through the exit. An empty list allows none."
  @spec allow_hosts(Tenant.t(), Actor.t(), term(), term()) :: {:ok, map()} | error()
  def allow_hosts(tenant, actor, network_id, hosts) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         true <- (is_list(hosts) and Enum.all?(hosts, &is_binary/1)) || {:error, :invalid},
         actor = in_network(actor, network),
         {:ok, _exit} <- Overlay.set_egress_allowlist(actor, network, hosts) do
      exit_view(actor, network)
    end
  end

  defp exit_view(actor, network) do
    with {:ok, exit} <- Overlay.egress_for(actor, network),
         do: {:ok, Map.take(exit, [:selected_service_id, :allowed_hosts])}
  end

  ## Reading what was sent

  defp in_network(%Actor{} = actor, network), do: %{actor | network_id: network.id}

  ## Access Policy (HuJSON ACLs)

  @doc "Reads the network's JSON access control policy."
  @spec get_policy(Tenant.t(), Actor.t(), term()) :: {:ok, map()} | error()
  def get_policy(tenant, actor, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, policy} <- Overlay.policy_for(in_network(actor, network), network) do
      {:ok, policy_view(policy)}
    end
  end

  @doc "Validates a HuJSON access control policy and runs inline tests without saving."
  @spec validate_policy(Tenant.t(), Actor.t(), term(), term()) :: {:ok, map()} | error()
  def validate_policy(tenant, actor, network_id, raw_policy) when is_binary(raw_policy) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, result} <- Overlay.validate_policy(in_network(actor, network), network, raw_policy) do
      {:ok,
       %{
         valid: true,
         tests_passed: result.tests_passed,
         compiled_rules: result.compiled_rules,
         warnings: result.warnings
       }}
    end
  end

  def validate_policy(tenant, _actor, network_id, _other) do
    with {:ok, _network} <- Lookup.network(tenant, network_id), do: {:error, :invalid}
  end

  @doc """
  Replaces the network's JSON access control policy.

  `opts` are `Sixnet.Overlay.Policies.set/4`'s, but that `:record` is called
  with the view this answers.
  """
  @spec put_policy(Tenant.t(), Actor.t(), term(), term(), keyword()) :: {:ok, map()} | error()
  def put_policy(tenant, actor, network_id, raw_policy, opts \\ [])

  def put_policy(tenant, actor, network_id, raw_policy, opts) when is_binary(raw_policy) do
    record = Keyword.get(opts, :record, fn _view -> :ok end)
    opts = Keyword.put(opts, :record, &record.(saved_view(&1, &2)))

    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, policy, meta} <-
           Overlay.set_policy(in_network(actor, network), network, raw_policy, opts) do
      {:ok, saved_view(policy, meta)}
    end
  end

  def put_policy(tenant, _actor, network_id, _other, _opts) do
    with {:ok, _network} <- Lookup.network(tenant, network_id), do: {:error, :invalid}
  end

  @doc "Clears the network's JSON access control policy."
  @spec delete_policy(Tenant.t(), Actor.t(), term(), keyword()) :: {:ok, map()} | error()
  def delete_policy(tenant, actor, network_id, opts \\ []) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, policy} <- Overlay.clear_policy(in_network(actor, network), network, opts) do
      {:ok, policy_view(policy)}
    end
  end

  defp saved_view(policy, %{tests_passed: _, warnings: _} = checked),
    do: Map.merge(policy_view(policy), checked)

  defp policy_view(policy) do
    %{
      policy: policy.raw_policy,
      revision: policy.revision,
      etag: policy.etag,
      updated_at: policy.updated_at
    }
  end

  ## Org-scoped Node Tags

  @doc "Sets org-scoped tags (`tag:*`) on one node in the network."
  @spec set_node_tags(Tenant.t(), Actor.t(), term(), term(), term()) :: {:ok, map()} | error()
  def set_node_tags(tenant, actor, network_id, node_id, tags) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, node} <- Lookup.past_node(tenant, network, node_id),
         true <- is_list(tags) || {:error, :invalid},
         {:ok, grant} <-
           Overlay.set_node_tags(in_network(actor, network), network, node.id, tags) do
      {:ok, %{node_id: grant.node_id, network_id: grant.organization_id, tags: grant.tags}}
    end
  end

  ## Bilateral Cross-Organization Links

  @doc "Lists open outgoing and incoming links for the network."
  @spec list_links(Tenant.t(), Actor.t(), term()) :: {:ok, map()} | error()
  def list_links(tenant, actor, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, %{outgoing: outgoing, incoming: incoming}} <-
           Overlay.list_org_links(in_network(actor, network), network) do
      {:ok,
       %{
         outgoing: Enum.map(outgoing, &link_view/1),
         incoming: Enum.map(incoming, &link_view/1)
       }}
    end
  end

  @doc "Offers a bilateral cross-org link to `consumer_slug`."
  @spec offer_link(Tenant.t(), Actor.t(), term(), term()) :: {:ok, map()} | error()
  def offer_link(tenant, actor, network_id, consumer_slug) when is_binary(consumer_slug) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, link, token} <-
           Overlay.offer_org_link(in_network(actor, network), network, consumer_slug) do
      {:ok, %{link: link_view(link), token: token}}
    end
  end

  def offer_link(tenant, _actor, network_id, _other) do
    with {:ok, _network} <- Lookup.network(tenant, network_id), do: {:error, :invalid}
  end

  @doc "Accepts a pending cross-org link offer using its one-time token."
  @spec accept_link(Tenant.t(), Actor.t(), term(), term()) :: {:ok, map()} | error()
  def accept_link(tenant, actor, network_id, token) when is_binary(token) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, link} <- Overlay.accept_org_link(in_network(actor, network), network, token) do
      {:ok, link_view(link)}
    end
  end

  def accept_link(tenant, _actor, network_id, _other) do
    with {:ok, _network} <- Lookup.network(tenant, network_id), do: {:error, :invalid}
  end

  @doc "Revokes an open cross-org link from either side."
  @spec revoke_link(Tenant.t(), Actor.t(), term(), term()) :: {:ok, map()} | error()
  def revoke_link(tenant, actor, network_id, link_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, link_uuid} <- Lookup.uuid(link_id),
         {:ok, link} <- Overlay.revoke_org_link(in_network(actor, network), network, link_uuid) do
      {:ok, link_view(link)}
    end
  end

  defp link_view(link) do
    %{
      id: link.id,
      status: link.status,
      provider: %{
        id: link.provider_org.id,
        slug: link.provider_org.slug,
        name: link.provider_org.name
      },
      consumer: %{
        id: link.consumer_org.id,
        slug: link.consumer_org.slug,
        name: link.consumer_org.name
      },
      accepted_at: link.accepted_at,
      revoked_at: link.revoked_at,
      inserted_at: link.inserted_at
    }
  end

  defp reason(attrs, done), do: Params.reason(attrs, "#{done} through the control API")

  # One of the nine and no other word: an Allow names none of a tenant's own.
  defp kind(kind) do
    with :error <- Kinds.fetch(kind), do: {:error, :invalid}
  end

  defp fetch(allowed, value) do
    with :error <- Map.fetch(allowed, value), do: {:error, :invalid}
  end

  defp port(port) do
    case Integer.parse(port) do
      {port, ""} when port in 1..65_535 -> {:ok, port}
      _not_a_port -> {:error, :invalid}
    end
  end

  defp destination(_kind, nil), do: {:ok, nil}

  # Only a kind that forwards to somewhere else on the node's own network
  # names a destination (`Sixnet.Overlay.Kinds`, `forwards`).
  defp destination(kind, destination)
       when is_binary(destination) and byte_size(destination) <= 255 do
    if Kinds.forwards?(kind) and destination =~ ~r/\A[^\s\/@]+:\d{1,5}\z/,
      do: {:ok, destination},
      else: {:error, :invalid}
  end

  defp destination(_kind, _destination), do: {:error, :invalid}

  defp optional(nil, _read), do: {:ok, nil}
  defp optional(value, read), do: read.(value)

  defp future(nil), do: {:error, :expiry_required}

  defp future(at) do
    with {:ok, at} <- Params.stored_time(at),
         do: if(DateTime.after?(at, DateTime.utc_now()), do: {:ok, at}, else: {:error, :invalid})
  end

  # The rows of the node a list is asked for, or every row where it names none.
  # A node is named by its id as the list itself writes it: another writing of
  # the same id names none, and no node has it.
  defp on_node(nil, _its, every), do: every.()

  defp on_node(node_id, its, _every) do
    case Ecto.UUID.cast(node_id) do
      {:ok, ^node_id} -> its.(node_id)
      _no_id -> []
    end
  end

  # An unknown value for a filter matches nothing, and neither does any value,
  # an empty one included, match a row that has none.
  defp matching(rows, filters, fields) do
    Enum.filter(rows, fn row ->
      Enum.all?(fields, fn field ->
        asked = filters[to_string(field)]
        held = Map.fetch!(row, field)
        is_nil(asked) or (not is_nil(held) and asked == to_string(held))
      end)
    end)
  end

  defp find(rows, fun) do
    case Enum.find(rows, fun) do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end
end
