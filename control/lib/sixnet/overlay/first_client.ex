defmodule Sixnet.Overlay.FirstClient do
  @moduledoc """
  The rules of the three kinds that are the first client's own: a Desk core's
  door (`desk`), a computer runner's door (`vmrunner`) and a network's Sites
  computer (`site_runtime`).

  `Sixnet.Overlay.Kinds` holds what every kind answers: who may declare it,
  who reaches it, what its node is told. These three have rules besides, which
  no answer in that table says and no other kind has. They were written for one
  product, and are kept so that product goes on working. Each is asked here, by
  the place that used to hold it as a clause of its own, and nowhere else.

  ## Reached by the atom alone

  Every function here matches the kind as the atom. A kind is an atom only
  when it is one of the nine in `Sixnet.Overlay.Kinds`' table: a word that
  arrived as data, a tenant's own kind among them, is a string
  (`Sixnet.Overlay.Kinds.from_word/1`) and matches none of these. So no
  definition a tenant writes, and no event, puts a service under these rules or
  takes one out from under them.

  Two functions read a word off the wire instead, before there is a service:
  `runner_word/1`, of a heartbeat, and `door_word?/1`, of a `declared` event
  about to be appended. Each matches one spelling, and both spellings are among
  the nine names no tenant may define.

  ## What is not here

  The operations that are these kinds' own stay where they are. Each is its own
  call, and a kind's word never selects it:

    * a Desk door: `Sixnet.Overlay.declare_machine_door/3`,
      `Sixnet.Overlay.Services.remove_door/5`, `withdraw_earlier_doors/3`,
      `stale_doors/1` and `withdraw_stale_door/2`;
    * a runner's door: `Sixnet.Overlay.RunnerDoorWorker`,
      `Sixnet.Overlay.runner_door/1` and
      `Sixnet.Overlay.Services.waiting_runner_doors/1`;
    * the Sites computer: `Sixnet.Overlay.Services.place_site_runtime/2` and
      `site_runtime_service/1`.

  Nor is what the table already says of the three: that a runner's door and the
  Sites computer are the gateway's alone and handed to a socket, that a Desk
  door is its owner's, and the Sites computer's port.
  """

  import Ecto.Query, only: [dynamic: 2]

  alias Sixnet.Overlay.NodeService

  @door :desk
  @runner :vmrunner
  @sites :site_runtime

  @owners_reason "a desk door, approved for its owner"

  @doc "The three kinds, in the order the moduledoc names them."
  @spec kinds() :: [:desk | :vmrunner | :site_runtime]
  def kinds, do: [@door, @runner, @sites]

  # ── A Desk core's door ────────────────────────────────────────────────────

  @doc """
  Whether a service is a Desk core's door.

  A withdrawn one comes back when its Desk starts again and declares it, never
  by an Allow, of its own kind or another; only a door is withdrawn as a door,
  and only a door off the door's port is a stale one.
  """
  @spec door?(NodeService.t() | nil) :: boolean()
  def door?(%NodeService{kind: @door}), do: true
  def door?(_service), do: false

  @doc "`door?/1` as a condition on a query whose first binding is the service."
  @spec where_door() :: Ecto.Query.dynamic_expr()
  def where_door, do: dynamic([service], service.kind == ^@door)

  @doc """
  Whether the word a `declared` event names as its kind is a door's. Asked
  before the event is appended, when there is no service to ask.
  """
  @spec door_word?(term()) :: boolean()
  def door_word?("desk"), do: true
  def door_word?(_word), do: false

  @doc """
  Whether a declaration of this kind may name the install whose door it is.
  Any other kind that names one is refused.
  """
  @spec names_install?(term()) :: boolean()
  def names_install?(@door), do: true
  def names_install?(_kind), do: false

  @doc """
  Whether declaring this kind takes the organization locks that changes to a
  Desk's links take (`Sixnet.Overlay.Services.lock_door_organizations/1`).
  """
  @spec locks_install_links?(term()) :: boolean()
  def locks_install_links?(@door), do: true
  def locks_install_links?(_kind), do: false

  @doc """
  Whether a live door is being declared by another install than the one that
  holds it, which takes the door over: `held` is the service on the port,
  `attrs` the declaration.

  A door alone: it has no destination. Declaring any other kind afresh could
  move its destination with the paths to it still open.
  """
  @spec taken_over?(NodeService.t(), map()) :: boolean()
  def taken_over?(%NodeService{kind: @door, desk_machine_id: held}, %{
        kind: @door,
        desk_machine_id: claim
      })
      when is_binary(claim),
      do: held != claim

  def taken_over?(%NodeService{}, _attrs), do: false

  @doc """
  The reason a door is approved in the call that declares it, when the call
  asks with the door's own word (`"desk_door"`): `{:ok, reason}`, or `:error`
  for any other kind or word.

  A person's own door, opened by their core, is approved whoever they are in
  the organization: only that person's own nodes reach it and the core admits
  only that person, so an admin's word adds nothing.
  """
  @spec approval_word(term(), term()) :: {:ok, String.t()} | :error
  def approval_word(@door, "desk_door"), do: {:ok, @owners_reason}
  def approval_word(_kind, _word), do: :error

  @doc """
  `approval_word/2` for a service a person declared on their own node, asked
  with `:desk_door`.
  """
  @spec approved_for_its_owner(NodeService.t(), term()) :: {:ok, String.t()} | :error
  def approved_for_its_owner(%NodeService{kind: @door}, :desk_door), do: {:ok, @owners_reason}
  def approved_for_its_owner(%NodeService{}, _approve), do: :error

  # ── A computer runner's door ──────────────────────────────────────────────

  @doc """
  Whether a client may put a service of this kind: `{:error, :server_only}` for
  a runner's door, which its server declares in its heartbeat, whatever the
  call says besides.
  """
  @spec put_by_a_client(term()) :: :ok | {:error, :server_only}
  def put_by_a_client(@runner), do: {:error, :server_only}
  def put_by_a_client(_kind), do: :ok

  @doc """
  The runner's door, when that is the word a heartbeat advertises: `{:ok,
  :vmrunner}`, or `:error` for any other word. Where the runner is registered
  decides whether the heartbeat may claim it, not who owns the node, so it is
  asked before the table of kinds and apart from it.
  """
  @spec runner_word(term()) :: {:ok, :vmrunner} | :error
  def runner_word("vmrunner"), do: {:ok, @runner}
  def runner_word(_word), do: :error

  @doc "A runner's door, as a condition on a query whose first binding is the service."
  @spec where_runner() :: Ecto.Query.dynamic_expr()
  def where_runner, do: dynamic([service], service.kind == ^@runner)

  @doc """
  Whether what is being declared or approved is a runner's door in an
  organization, which exists only where a runner is registered.
  """
  @spec runner_door?(term()) :: boolean()
  def runner_door?(%{kind: @runner, organization_id: _org_id}), do: true
  def runner_door?(_attrs), do: false

  # ── A network's Sites computer ────────────────────────────────────────────

  @doc """
  Whether a service is the one placed on a network's dedicated Sites computer.

  Only `Sixnet.Overlay.Services.place_site_runtime/2` decides about that one:
  it keeps its port against every declaration, live or withdrawn; no call
  approves it; and it is leased only while it is still the service of the
  network's dedicated computer.
  """
  @spec placed?(NodeService.t() | nil) :: boolean()
  def placed?(%NodeService{kind: @sites}), do: true
  def placed?(_service), do: false
end
