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
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Nodes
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

  The file is made before the key, readable by its owner alone, and never
  written over: a key is shown once, so `{:error, :file_exists}` rather than
  lose one that may be in use. Nothing is left at `path` when a step fails.
  """
  @spec run(Path.t()) :: {:ok, result()} | {:error, term()}
  def run(path) when is_binary(path) do
    case Overlay.platform_gateway_node() do
      %Node{} = node -> placed(:already_placed, node)
      nil -> join_or_place(path)
    end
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
    with :ok <- create_private(path) do
      try do
        with {:ok, minted} <- Overlay.create_enrollment_for_machine(actor, machine),
             :ok <- keep(actor, minted, path) do
          enrollment = minted.enrollment

          {:ok,
           {:minted, %{enrollment_id: enrollment.id, expires_at: enrollment.preauth_expires_at}}}
        else
          {:error, reason} ->
            File.rm(path)
            {:error, reason}
        end
      rescue
        error ->
          File.rm(path)
          reraise error, __STACKTRACE__
      end
    end
  end

  # A key that could not be kept is one nobody holds, so it is withdrawn.
  defp keep(actor, minted, path) do
    with {:error, reason} <- File.write(path, contents(minted)) do
      EnrollmentFlow.abandon(actor, minted.enrollment, "its key could not be written down")
      {:error, {:file, reason}}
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

  # The shell makes it, because `File` cannot say who may read a file until
  # after it has made one that others can open. `set -C` refuses one that is
  # there.
  defp create_private(path) do
    if match?({:ok, _stat}, File.lstat(path)) do
      {:error, :file_exists}
    else
      script = ~S(umask 077; set -C; : > "$1")

      case System.cmd("sh", ["-c", script, "sh", path], stderr_to_stdout: true) do
        {_output, 0} -> :ok
        {output, _status} -> {:error, {:file, String.trim(output)}}
      end
    end
  end
end
