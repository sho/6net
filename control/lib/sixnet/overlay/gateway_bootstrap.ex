defmodule Sixnet.Overlay.GatewayBootstrap do
  @moduledoc """
  Stands up the platform's gateway on an installation that has none.

  Until the platform has a gateway, every enrolment is refused `no_gateway`.
  The gateway is itself a node, on a machine in the platform's own network, so
  standing it up takes two steps with the gateway's own start between them:

    1. mint the key it joins with, and write that to a file;
    2. once it has joined, give it its address and its listener in the
       platform's network.

  `run/1` works out which step is next from what is there, so an operator runs
  the same command before and after starting the gateway, and can run it again
  after a failure. Every other network is given the gateway with its first
  enrolment (`Sixnet.Overlay.ensure_gateway/1`).

  Operators reach this through `Sixnet.Release.bootstrap_gateway/1`.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Repo
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Subject

  # What the platform's machine is found by, and what its node is named after.
  # No client can make a machine in the platform's network.
  @label "gateway"

  @type result ::
          {:minted, %{enrollment_id: Ecto.UUID.t(), expires_at: DateTime.t()}}
          | {:placed | :already_placed, %{node_id: Ecto.UUID.t(), address: String.t()}}

  @doc """
  Takes the next step. `path` is where the join material goes, if that is it.

    * `{:already_placed, gateway}`: there is a gateway. Nothing is changed.
    * `{:placed, gateway}`: the gateway had joined, and now has its address and
      listener.
    * `{:minted, enrollment}`: no gateway has joined. `path` holds a new key.

  The file appears at `path` whole, readable by its owner alone, and never in
  place of another: a key is shown once, so `{:error, :file_exists}` rather
  than lose one that may be in use. A step that fails puts nothing at `path`
  and removes nothing from it.
  """
  @spec run(Path.t()) :: {:ok, result()} | {:error, term()}
  def run(path) when is_binary(path) do
    case Overlay.platform_gateway_node() do
      %Node{} = node -> placed(:already_placed, node)
      nil -> join_or_place(path)
    end
  end

  @doc """
  Mints the key another node joins with as the gateway's machine, on an
  installation that has its gateway, or had one (`moved_from/0`): the first
  step of moving the gateway to another node (`Sixnet.Overlay.GatewayMove`).
  `path` as for `run/1`.

  The node that joins with it is given nothing by joining. It is the one
  `Sixnet.Overlay.GatewayMove.begin/1` then names the gateway, so the key is
  as much a secret as the first gateway's.

    * `{:error, :no_gateway}`: there is no gateway and none was moved from.
      `run/1` stands the first one up.
    * `{:error, {:joined, node}}`: a node has joined to take the gateway
      already, and a second would leave two to choose from. Where it is not
      the one that was meant, `Sixnet.Overlay.GatewayMove.discard/1` ends it.
    * `{:error, :file_exists}`: as for `run/1`, and nothing is changed.

  One key is good at a time. A key minted before for the gateway's machine
  and not yet used is ended first, so a file that was lost is not a key left
  lying: the run that replaces it is what ends it. Where one could not be
  ended no other is minted (`{:error, :key_outstanding}`), and a key that
  finds another beside it once it is minted, which is two runs at once, is
  ended itself (`{:error, :minted_beside}`): two such runs may leave no key,
  and never two.
  """
  @spec another(Path.t()) ::
          {:ok, {:minted, %{enrollment_id: Ecto.UUID.t(), expires_at: DateTime.t()}}}
          | {:error,
             :no_gateway
             | {:joined, Node.t()}
             | :file_exists
             | :key_outstanding
             | :minted_beside
             | term()}
  def another(path) when is_binary(path) do
    actor = Actor.system(:gateway_move, network_id: Network.platform_id())

    with %Node{} = gateway <-
           Overlay.platform_gateway_node() || moved_from() || {:error, :no_gateway},
         {:ok, machine} <- machine(),
         nil <- successor(machine, gateway),
         :ok <- vacant(path),
         :ok <- supersede(actor, machine),
         {:ok, {:minted, %{enrollment_id: id}}} = minted <- mint(actor, machine, path),
         :ok <- alone(actor, machine, id) do
      minted
    else
      %Node{} = joined -> {:error, {:joined, joined}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The node a move of the gateway goes to: the last to join as the gateway's
  machine after `gateway`'s own node did, or `nil` when none has. With no
  `gateway`, the last to join.

  A node that joined before the gateway's is the one a move came from, and is
  never its successor: a move run twice does not go back. That holds where the
  gateway's node is revoked too, so `gateway` may be `moved_from/0`'s.
  """
  @spec successor(Node.t() | nil) :: Node.t() | nil
  def successor(gateway) do
    case Repo.one(standing_machine()) do
      nil -> nil
      %Subject{} = machine -> successor(machine, gateway)
    end
  end

  defp successor(%Subject{} = machine, gateway) do
    active = Map.new(Nodes.active_for_machine(machine.id), &{&1.id, &1})

    # Where the gateway's node is on another machine it is not in the list, and
    # every node of this one joined for a move.
    machine
    |> last_joined()
    |> Enum.take_while(&(is_nil(gateway) or &1 != gateway.id))
    |> Enum.find_value(&active[&1])
  end

  # Every node that has joined as the machine, the last first. The revoked are
  # among them: a gateway that was revoked still says which came after it.
  defp last_joined(%Subject{id: machine_id}) do
    Repo.all(
      from(claim in NodeClaim,
        where: claim.machine_id == ^machine_id,
        order_by: [desc: claim.claimed_at, desc: claim.id],
        select: claim.node_id
      )
    )
  end

  @doc """
  The node that was the installation's gateway last, where there is none now:
  the one whose listener was last taken out of the platform's own network. A
  revocation of the gateway's node takes it out, and so does its removal by
  hand. `nil` where there has been no gateway.
  """
  @spec moved_from() :: Node.t() | nil
  def moved_from do
    Repo.one(
      from(service in NodeService,
        join: node in Node,
        on: node.id == service.node_id,
        where: service.organization_id == ^Network.platform_id(),
        where: service.kind == :gateway and service.status == :removed,
        order_by: [desc: service.updated_at, desc: service.id],
        limit: 1,
        select: node
      )
    )
  end

  @doc "Whether the node is one that joined as the gateway's machine and is on the network."
  @spec joined?(Node.t()) :: boolean()
  def joined?(%Node{id: node_id}) do
    case Repo.one(standing_machine()) do
      nil ->
        false

      %Subject{id: machine_id} ->
        Enum.any?(Nodes.active_for_machine(machine_id), &(&1.id == node_id))
    end
  end

  @doc """
  Those of these nodes that are a gateway, by id: a machine of the platform's
  that has been declared a network's gateway, in any network and whether or not
  the listener still stands, or that joined as the gateway's machine.

  So both nodes of a move are, from the new one's joining until the old one is
  revoked, and the host of a runner is not.
  """
  @spec gateways([Node.t()]) :: MapSet.t(Ecto.UUID.t())
  def gateways(nodes) do
    nodes = Map.new(nodes, &{&1.id, &1})

    platforms =
      Repo.all(
        from(claim in NodeClaims.of_platform_machines(),
          where: claim.node_id in ^Map.keys(nodes),
          distinct: true,
          select: claim.node_id
        )
      )

    declared =
      Repo.all(
        from(service in NodeService,
          where: service.node_id in ^platforms and service.kind == :gateway,
          distinct: true,
          select: service.node_id
        )
      )

    joined = Enum.filter(platforms -- declared, &joined?(Map.fetch!(nodes, &1)))

    MapSet.new(declared ++ joined)
  end

  # Ends the keys minted for the machine that nobody has joined with.
  # `EnrollmentFlow.abandon/3` answers `:ok` for one it could not end too, so
  # what is left afterwards is asked.
  defp supersede(actor, %Subject{} = machine) do
    for unused <- unused(machine),
        do: EnrollmentFlow.abandon(actor, unused, "another key was minted in its place")

    if unused(machine) == [], do: :ok, else: {:error, :key_outstanding}
  end

  # A key minted while this one was is beside it now. Neither run can tell
  # which the operator means to use, so each ends its own.
  defp alone(actor, %Subject{} = machine, id) do
    case Enum.split_with(unused(machine), &(&1.id == id)) do
      {_mine, []} ->
        :ok

      {mine, _beside} ->
        for own <- mine,
            do: EnrollmentFlow.abandon(actor, own, "another key was minted beside it")

        {:error, :minted_beside}
    end
  end

  defp unused(%Subject{id: machine_id}) do
    Repo.all(
      from(enrollment in Enrollment,
        where: enrollment.machine_id == ^machine_id and enrollment.state in [:minting, :issued]
      )
    )
  end

  defp join_or_place(path) do
    actor = Actor.system(:overlay_bootstrap, network_id: Network.platform_id())

    with {:ok, machine} <- machine() do
      # The last to join, if a key was minted twice and both were used.
      case List.last(Nodes.active_for_machine(machine.id)) do
        nil -> mint(actor, machine, path)
        %Node{} = node -> place(actor, node)
      end
    end
  end

  # Also finishes a placement that stopped half way.
  defp place(actor, node) do
    with {:ok, _placement} <-
           Overlay.place_gateway(actor, node, Overlay.platform_organization()),
         do: placed(:placed, node)
  end

  defp placed(how, node) do
    with {:ok, %{address: address}} <- Overlay.gateway_endpoint(Network.platform_id()),
         do: {:ok, {how, %{node_id: node.id, address: address}}}
  end

  # Found by what it is and not by a fixed id: ids are the clients' to choose,
  # so one of them could hold it. The lock keeps two runs from making two.
  defp machine do
    Repo.transact(fn ->
      with :ok <- Overlay.lock_machine_organizations([Network.platform_id()]) do
        case Repo.one(standing_machine()) do
          nil ->
            Subjects.put(%{
              id: UUIDv7.generate(),
              kind: "machine",
              label: @label,
              organization_id: Network.platform_id()
            })

          %Subject{} = machine ->
            {:ok, machine}
        end
      end
    end)
  end

  defp standing_machine do
    from(s in Subject,
      where: s.organization_id == ^Network.platform_id(),
      where: s.kind == "machine" and s.label == @label,
      where: is_nil(s.removed_at) and is_nil(s.computer_id) and is_nil(s.tenant_id),
      order_by: [asc: s.inserted_at, asc: s.id],
      limit: 1
    )
  end

  defp mint(actor, machine, path) do
    with :ok <- vacant(path),
         {:ok, staging} <- private_directory(Path.dirname(path)) do
      try do
        with {:ok, minted} <- Overlay.create_enrollment_for_machine(actor, machine),
             :ok <- keep(actor, minted, staging, path) do
          enrollment = minted.enrollment

          {:ok,
           {:minted, %{enrollment_id: enrollment.id, expires_at: enrollment.preauth_expires_at}}}
        end
      after
        # Never `path`: what is there after a failure is somebody else's.
        File.rm_rf(staging)
      end
    end
  end

  # A key that could not be kept is one nobody holds, so it is withdrawn.
  defp keep(actor, minted, staging, path) do
    file = Path.join(staging, "key")

    with :ok <- write_private(file, contents(minted)),
         :ok <- File.ln(file, path) do
      :ok
    else
      {:error, reason} ->
        EnrollmentFlow.abandon(actor, minted.enrollment, "its key could not be written down")
        {:error, if(reason == :eexist, do: :file_exists, else: {:file, reason})}
    end
  end

  # What the gateway's container is started with, as an env file.
  defp contents(minted) do
    """
    # Joins the platform's gateway to the network, once, before
    # #{DateTime.to_iso8601(minted.enrollment.preauth_expires_at)}. Secret: delete it once the gateway has joined.
    # The head to join through: #{Overlay.head_control_url()}
    OVERLAY_ENROLLMENT_ID=#{minted.enrollment.id}
    OVERLAY_PREAUTH_KEY=#{minted.preauth_key}
    OVERLAY_NONCE=#{minted.nonce}
    """
  end

  # Asked before the key is minted, to spare one. What settles it is the link
  # in `keep/4`, which fails on anything at `path`, a symlink included.
  defp vacant(path) do
    if match?({:ok, _stat}, File.lstat(path)), do: {:error, :file_exists}, else: :ok
  end

  # Where the file is written before it is linked to its name. A new file can be
  # opened by others until its mode is set, and stays open to whoever did, so
  # it is made where nobody else can reach it. Beside `path`, because a link
  # cannot cross file systems, and before the key, because a place that cannot
  # be written to should not cost one.
  defp private_directory(parent) do
    name = ".gateway-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    directory = Path.join(parent, name)

    with :ok <- File.mkdir(directory),
         :ok <- File.chmod(directory, 0o700) do
      {:ok, directory}
    else
      {:error, reason} -> {:error, {:file, reason}}
    end
  end

  # The mode is set before the secret is written, and the secret goes to the
  # file that was opened, whatever has its name by then.
  defp write_private(file, contents) do
    with {:ok, device} <- File.open(file, [:write, :exclusive, :raw]) do
      written =
        with :ok <- File.chmod(file, 0o600), do: :file.write(device, contents)

      closed = :file.close(device)
      with :ok <- written, do: closed
    end
  end
end
