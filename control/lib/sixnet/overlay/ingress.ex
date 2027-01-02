defmodule Sixnet.Overlay.Ingress do
  @moduledoc """
  The two questions the overlay listener answers before a request is a request:
  **where did this come from**, and **is this the credential that node holds**.

  Both are decisions, so both are here rather than in the plugs that ask them
  (`SixnetWeb.Plugs.OverlayIngress` and
  `SixnetWeb.Plugs.OverlayNodeAuth`). The plugs read headers and turn an
  answer into a status code; nothing about identity is decided in
  `lib/sixnet_web`.

  ## An address is not a claim, it is an allocation

  Every node → Sixnet request over the overlay carries `X-Overlay-Peer`, the
  address the gateway attributed to the connection it read the request off.
  Resolution is the exact inverse of how that address was issued: the `/80` is
  an organization's (`Sixnet.Overlay.Prefix`), the low 32 bits are a
  `node_grants.host_index`, and the pair names one grant. There is no address
  column anywhere and there must not be one — an organization's prefix and a
  node's address cannot disagree while only one of them is written down.

  A resolved peer is a **live** one, in both senses: the grant is `active` and
  the node is `active`. A deactivated grant is an address the organization has
  taken back, and a revoked node is a machine somebody has taken away; neither
  is refused by anything else on this path, so both are refused here. Host
  indices are never recycled (design §2), so an address that resolves to
  nothing has never named anything else either.

  ## Trusting the header is somebody else's decision

  Whether `X-Overlay-Peer` may be believed at all is
  `Sixnet.Overlay.Ingress.PeerVerifier` — one configured module, replaced by
  S4's HMAC verifier without touching the resolution above. See that behaviour
  for why that seam is a module rather than a branch.

  ## The credential is the node's, and only that node's

  `admit_credential/2` compares a presented bearer against the
  `node_credential_hash` of the node the ADDRESS resolved to, which is what
  makes a stolen credential useless off-net: master §2.8's rule is that both
  have to agree, and the address half cannot be forged from outside the
  overlay. It is also why the check takes the resolved node rather than looking
  a node up by credential — a credential is not an identity here, it is a
  confirmation of one.

  `POST /overlay/self/revoke` deliberately lives outside this ingress pipeline.
  It accepts a body node id confirmed by that node's credential from off the
  overlay, solely to revoke that identity. It grants no access, uses a fixed
  node-self actor/reason, and rate-limits before comparing the hash. All other
  node-credential requests still require the attributed overlay address.
  """

  import Ecto.Query

  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Ingress.InsecureLoopback
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Repo

  @typedoc "Who the caller is, once the address has been believed and resolved."
  @type peer :: %{
          address: String.t(),
          node: Node.t(),
          grant: NodeGrant.t(),
          organization: Network.t()
        }

  @doc """
  Turns a peer claim into the node it names, or says why it will not.

  `{:ok, %{address:, node:, grant:, organization:}}`.

  `:verifier` names the `Sixnet.Overlay.Ingress.PeerVerifier` to ask,
  overriding the configured one. It is how the listener's pipeline can be
  built with an explicit verifier and how a test says "refuse this" without
  writing application env that every other test shares.

  The refusals, in the order they are reached:

    * whatever the configured `Sixnet.Overlay.Ingress.PeerVerifier` refused
      with — `:peer_unverified` from S3's, and S4's own vocabulary for a stale
      timestamp or a signature that does not check out. Nothing was looked up,
      and the reason is passed through rather than flattened: the verifier is
      the only thing that knows why it would not believe a header, and the
      caller of this function is what turns a reason into a status.
    * `:invalid_peer` — the address is not an IPv6 address, or not one this
      scheme could have issued (a wrong ULA, a reserved organization index, a
      host index of zero).
    * `:unknown_peer` — a well-formed overlay address that names no live grant:
      never allocated, the grant deactivated, or the node revoked. One answer
      for all three on purpose — an unauthenticated caller sweeping the space
      must not be able to tell "never issued" from "issued and withdrawn".
    * `:organization_closed` — the address resolved to a live node and grant
      of an organization that is closed. The peer is resolved whatever the
      organization's state and refused after: a close revokes nothing, so the
      same node with the same credential is admitted again after a reopen,
      and its refusal must not read as `:unknown_peer`, which tells a node to
      enrol again.
    * `:claim_expired` — the address is a device's place in a network whose
      tenant's claim on it has lapsed (`Sixnet.Overlay.ClaimExpiry`).
      Refused after resolving for the reason a closed organization is: the
      lapse ended nothing, and the same device with the same credential is
      admitted again once the claim is renewed.
  """
  @spec admit(Sixnet.Overlay.Ingress.PeerVerifier.claim()) ::
          {:ok, peer()}
          | {:error,
             :invalid_peer | :unknown_peer | :organization_closed | :claim_expired | atom()}
  @spec admit(Sixnet.Overlay.Ingress.PeerVerifier.claim(), keyword()) ::
          {:ok, peer()}
          | {:error,
             :invalid_peer | :unknown_peer | :organization_closed | :claim_expired | atom()}
  def admit(claim, opts \\ [])

  def admit(%{address: address} = claim, opts) when is_binary(address) do
    with :ok <- Keyword.get_lazy(opts, :verifier, &verifier/0).verify(claim),
         {:ok, resolved} <- resolve(address),
         :ok <- open(resolved.organization),
         :ok <- claimed(resolved) do
      {:ok, Map.put(resolved, :address, address)}
    end
  end

  # A second query, and only for a peer already resolved in an open
  # organization: `resolve/1` has callers that are not a device's poll.
  defp claimed(%{node: %Node{id: node_id}, organization: %Network{} = organization}) do
    if ClaimExpiry.lapsed_place?(node_id, organization),
      do: {:error, :claim_expired},
      else: :ok
  end

  # Read with the grant, in `granted/2`'s one query, so this is the
  # organization's state now.
  defp open(%Network{} = organization) do
    if Network.closed?(organization), do: {:error, :organization_closed}, else: :ok
  end

  @doc """
  The live node an overlay address names, its grant and its organization: the
  same one query `admit/2` ends in, without the peer verifier, for a caller
  that read the address off its own socket rather than a header (a Desk core's
  door, `Sixnet.Sessions.Door`). `:invalid_peer` for anything that is not
  an overlay address, `:unknown_peer` for one no active grant holds.
  """
  @spec resolve(String.t()) ::
          {:ok, %{node: Node.t(), grant: NodeGrant.t(), organization: Network.t()}}
          | {:error, :invalid_peer | :unknown_peer}
  def resolve(address) when is_binary(address) do
    with {:ok, parsed} <- parse(address),
         {:ok, prefix, host_index} <- located(parsed),
         {:ok, node, grant, organization} <- granted(prefix, host_index) do
      {:ok, %{node: node, grant: grant, organization: organization}}
    end
  end

  @doc """
  The peers `admit/2` would admit now at these addresses, in the order asked,
  but for the header's signature, which is the request's and not the address's.

  The same query and the same refusals, for a list at once: an address that is
  refused there, whatever the reason, is left out here. `:invalid_peer` if any
  of them is not an overlay address.
  """
  @spec admissible([String.t()]) :: {:ok, [peer()]} | {:error, :invalid_peer}
  def admissible(addresses) when is_list(addresses) do
    with {:ok, asked} <- locate_all(addresses) do
      open =
        for {key, resolved} <- granted_at(asked),
            open(resolved.organization) == :ok,
            into: %{},
            do: {key, resolved}

      lapsed =
        open |> Map.values() |> Enum.map(&{&1.node.id, &1.organization}) |> ClaimExpiry.lapsed()

      {:ok,
       for {address, key} <- asked,
           %{node: node, organization: organization} = resolved <- List.wrap(open[key]),
           not MapSet.member?(lapsed, {node.id, organization.tenant_id}) do
         Map.put(resolved, :address, address)
       end}
    end
  end

  defp locate_all(addresses) do
    Enum.reduce_while(addresses, {:ok, []}, fn address, {:ok, asked} ->
      with {:ok, parsed} <- parse(address),
           {:ok, prefix, host_index} <- located(parsed) do
        {:cont, {:ok, [{address, {prefix, host_index}} | asked]}}
      else
        refused -> {:halt, refused}
      end
    end)
    |> case do
      {:ok, asked} -> {:ok, Enum.reverse(asked)}
      refused -> refused
    end
  end

  @doc """
  Whether `presented` is the credential this node was issued.

  `node` is the node the ADDRESS resolved to and nothing else: a credential
  confirms an identity here, it does not supply one (master §2.8).

    * `{:error, :node_revoked}` — the node has been revoked. Refused before the
      comparison, because a revoked node's hash is whatever the fold left on
      the row and a machine somebody has taken away must not be admitted by it.
    * `{:error, :bad_credential}` — the credential does not match, or the node
      has never been issued one. `Sixnet.Overlay.Credentials.verify/2`
      compares hashes in constant time and matches nothing against `nil`.
  """
  @spec admit_credential(Node.t(), String.t()) ::
          :ok | {:error, :node_revoked | :bad_credential}
  def admit_credential(%Node{status: :revoked}, presented) when is_binary(presented),
    do: {:error, :node_revoked}

  def admit_credential(%Node{node_credential_hash: hash}, presented) when is_binary(presented) do
    if Credentials.verify(presented, hash), do: :ok, else: {:error, :bad_credential}
  end

  @doc """
  The peer verifier this deployment is running.

  Application config, read per call rather than into a module attribute, so an
  operator can see what is configured without a deploy and a test can swap it.
  """
  @spec verifier() :: module()
  def verifier do
    Application.get_env(:sixnet, __MODULE__, [])
    |> Keyword.get(:peer_verifier, InsecureLoopback)
  end

  # `parse_ipv6strict_address` and not `parse_address`: an overlay address is
  # always IPv6, and accepting the v4 spelling of one would be accepting a
  # second name for the same thing.
  defp parse(address) do
    case address |> String.to_charlist() |> :inet.parse_ipv6strict_address() do
      {:ok, tuple} -> {:ok, %Postgrex.INET{address: tuple, netmask: 128}}
      {:error, :einval} -> {:error, :invalid_peer}
    end
  end

  defp located(%Postgrex.INET{} = address) do
    case Prefix.locate(address) do
      {:ok, prefix, host_index} -> {:ok, prefix, host_index}
      {:error, :not_an_overlay_address} -> {:error, :invalid_peer}
    end
  end

  # One query: the organization is found BY its prefix, which is what makes the
  # address the lookup key rather than something compared afterwards.
  defp granted(prefix, host_index) do
    Repo.one(
      from([grant, organization] in live(),
        where: organization.overlay_prefix == ^prefix and grant.host_index == ^host_index
      )
    )
    |> case do
      {node, grant, organization} -> {:ok, node, grant, organization}
      nil -> {:error, :unknown_peer}
    end
  end

  # `granted/2` for a list, by the place asked for. Its plan goes by the
  # statistics of `networks` and `node_grants`: with none, as in a database just
  # restored, PostgreSQL may compare every place asked for with every other of
  # the same host index. `docs/restore.md` has them made before a start.
  defp granted_at(asked) do
    {prefixes, host_indexes} = asked |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.unzip()

    for {node, grant, organization} <-
          Repo.all(
            from([grant, organization] in live(),
              join:
                place in fragment(
                  "SELECT * FROM unnest(?::inet[], ?::bigint[]) AS place (prefix, host_index)",
                  ^prefixes,
                  ^host_indexes
                ),
              on:
                organization.overlay_prefix == place.prefix and
                  grant.host_index == place.host_index
            )
          ),
        into: %{} do
      {{organization.overlay_prefix, grant.host_index},
       %{node: node, grant: grant, organization: organization}}
    end
  end

  # What a resolved peer is: an active place of an active node.
  defp live do
    from(grant in NodeGrant,
      join: organization in Network,
      on: organization.id == grant.organization_id,
      join: node in Node,
      on: node.id == grant.node_id,
      where: grant.status == ^:active and node.status == ^:active,
      select: {node, grant, organization}
    )
  end
end
