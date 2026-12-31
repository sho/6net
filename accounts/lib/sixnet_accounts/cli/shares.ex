defmodule SixnetAccounts.Cli.Shares do
  @moduledoc """
  `6net share` and `6net unshare`: a port of the token's own device, opened to
  the same person's other devices in one organisation, and closed again.

  The organisation is always named, and so is the kind. The kind is one a
  person's device may have: `ssh`, `desk` or `api`. The control API lets
  6net's gateway reach `api`, and keeps it out of `ssh` and `desk`. Nobody but
  the person's own devices in that organisation reaches any of them.

  Both are commands in the organisation's lane (`PUT …/services/:port` and its
  approval, or `DELETE …/services/:id`), so neither is lost and neither passes
  a removal. Sharing needs a membership whose "add" is in force there, and a
  device that already has its address in the organisation. Neither is done
  with a token whose device is another account's by now: it is answered
  `not_joined`, as a token bound to no device is.

  Leaving the organisation, or being removed from it, withdraws the share
  (`SixnetAccounts.Orgs`), and coming back does not restore it. So does keeping
  the device out of it (`SixnetAccounts.Cli.Absences`), and so does its being
  listed there no more, for whatever reason. A share does not come back by
  itself: its person asks for it again, and each asking is sent.
  The shares in force are read from the control API when asked for (`live/2`),
  not copied. A port can be open there with no share here, where this service's
  database was restored: `unshare/3` closes that one too, and nothing here opens
  one that its person did not ask for.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.DeviceAddress
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Share
  alias SixnetAccounts.Repo

  @kinds ~w(ssh desk api)
  @read_ms 5_000

  @type error ::
          :not_joined
          | :invalid_request
          | :not_found
          | :org_not_ready
          | :device_not_in_org
          | :port_taken
          | :retry
          | :token_ended
          | :account_closed

  @doc "The kinds a person's device may share."
  def kinds, do: @kinds

  @doc "Whether the control API lets 6net's gateway reach a share of this kind."
  @spec gateway_access?(String.t()) :: boolean()
  def gateway_access?(kind), do: kind == "api"

  ## Sharing

  @doc """
  Shares a port of the token's device in one organisation: `%{"org" => slug,
  "port" => 1..65535, "kind" => "ssh" | "desk" | "api"}`.

  Returns the share and the command that puts it in force. What is shared
  already is asked for again, unless a command for it waits that was never sent:
  the control API may have closed the port since, and this service not have read
  of it.
  Deliver the organisation's lane once this has returned.
  """
  @spec share(Account.t(), CliToken.t(), map()) ::
          {:ok, Org.t(), Share.t(), Command.t()} | {:error, error()}
  def share(%Account{} = account, %CliToken{} = token, params) do
    with {:ok, node_id} <- joined(account, token),
         {:ok, slug, port} <- place(params),
         {:ok, kind} <- kind(params["kind"]),
         {:ok, org, _role} <- Orgs.for_member(account, slug),
         :ok <- membership_in_force(org, account.id),
         :ok <- addressed(org, node_id) do
      Repo.transact(fn ->
        with {:ok, account} <- Accounts.lock_active(account.id),
             {:ok, _token} <- Tokens.lock_live(token.id),
             org = Orgs.lock(org.id),
             :ok <- open(org),
             :ok <- still_member(org, account.id),
             :ok <- membership_in_force(org, account.id) do
          case live_share(org.id, node_id, port) do
            nil ->
              share =
                Repo.insert!(%Share{
                  org_id: org.id,
                  account_id: account.id,
                  node_id: node_id,
                  port: port,
                  kind: kind
                })

              {:ok, {org, share, Commands.share_port(org, share, Commands.actor(account))}}

            %Share{kind: ^kind} = share ->
              {:ok, ask_again(org, share, Commands.actor(account))}

            %Share{} ->
              {:error, :port_taken}
          end
        end
      end)
      |> case do
        {:ok, {org, share, command}} -> {:ok, org, share, command}
        error -> error
      end
    end
  end

  # `updated_at` is when it was last asked for, which `withdraw_unlisted/3` goes by.
  # A command that was sent goes out again under its own key, and may be given the
  # answer it had then, so it does not do for this.
  defp ask_again(org, share, actor) do
    share = share |> Ecto.Changeset.change(updated_at: DateTime.utc_now()) |> Repo.update!()
    {org, share, unsent_share(share) || Commands.share_port(org, share, actor)}
  end

  ## Unsharing

  @doc """
  Stops sharing a port of the token's device in one organisation: `%{"org" =>
  slug, "port" => 1..65535}`. Stopping what is not shared is not an error.

  Where no share is live here, the control API is asked what it has on the port,
  and that is closed. `{:error, :retry}` when it does not answer, or not so that
  it can be read: nothing is written then, and the port may be open.

  Returns the command that takes it away, or the one already doing so, or
  `nil` when there is nothing to send, since nothing is on the port there. A share
  that is live here is followed by its removal though it was never sent.
  """
  @spec unshare(Account.t(), CliToken.t(), map()) ::
          {:ok, Org.t(), Command.t() | nil} | {:error, error()}
  def unshare(%Account{} = account, %CliToken{} = token, params) do
    with {:ok, node_id} <- joined(account, token),
         {:ok, slug, port} <- place(params),
         {:ok, org, _role} <- Orgs.for_member(account, slug),
         {:ok, left} <- left_there(org.id, node_id, port) do
      Repo.transact(fn ->
        with {:ok, account} <- Accounts.lock_active(account.id),
             {:ok, _token} <- Tokens.lock_live(token.id),
             org = Orgs.lock(org.id) do
          case live_share(org.id, node_id, port) do
            nil ->
              doing_so = unfinished_unshare(org.id, node_id, port)
              {:ok, {org, doing_so || close(org, account, node_id, left)}}

            share ->
              {:ok, {org, withdraw(org, share, Commands.actor(account))}}
          end
        end
      end)
      |> case do
        {:ok, {org, command}} -> {:ok, org, command}
        error -> error
      end
    end
  end

  # What the control API has on the port, where nothing here says that it has
  # anything: `nil` where it has nothing, or this service knows of it.
  defp left_there(org_id, node_id, port) do
    if live_share(org_id, node_id, port) || unfinished_unshare(org_id, node_id, port) do
      {:ok, nil}
    else
      path = "/networks/#{org_id}/services?node_id=#{node_id}"

      case Client.call(%{method: :get, path: path}, timeout_ms: @read_ms) do
        {:ok, %Answer{status: 200, body: %{"services" => services}}} when is_list(services) ->
          if Enum.all?(services, &service?/1),
            do: {:ok, Enum.find(services, &(&1["port"] == port and &1["state"] != "removed"))},
            else: {:error, :retry}

        {:ok, %Answer{status: 404, error: "not_found"}} ->
          {:ok, nil}

        _no_answer ->
          {:error, :retry}
      end
    end
  end

  # One that cannot be read is not one that is not there.
  defp service?(%{"port" => port, "kind" => kind, "state" => state}),
    do: is_integer(port) and is_binary(kind) and is_binary(state)

  defp service?(_other), do: false

  defp close(_org, _account, _node_id, nil), do: nil

  # It has a share here from now, withdrawn, so that its removal is not lost with
  # its command (`SixnetAccounts.Control.Reconcile`). That does not name the
  # service: the removal looks for it when it is sent, and may find it gone.
  defp close(org, account, node_id, %{"port" => port, "kind" => kind}) do
    share =
      Repo.insert!(%Share{
        org_id: org.id,
        account_id: account.id,
        node_id: node_id,
        port: port,
        kind: kind,
        removed_at: DateTime.utc_now()
      })

    Commands.unshare_port(org, share, Commands.actor(account))
  end

  # Marks it withdrawn here. What is not on its way is cancelled, and its removal
  # goes in the lane whether it was sent or not: the port may be open by a share
  # that is not here. The removal looks for the service, and may find none.
  defp withdraw(org, share, actor) do
    now = DateTime.utc_now()
    share |> Ecto.Changeset.change(removed_at: now) |> Repo.update!()

    Repo.update_all(
      from(c in unsent(),
        where: c.lane == ^org.id and c.kind == :share_port,
        where: fragment("?->>'share_id'", c.body) == ^share.id
      ),
      set: [state: :cancelled, updated_at: now]
    )

    Commands.unshare_port(org, share, actor)
  end

  @doc """
  Withdraws every live share of the account's device in an organisation it was
  just kept out of. Each goes as `unshare/3` has it, followed by its removal, so
  that none is open once the device is let back.

  Returns the lanes to deliver, none where nothing was shared.
  """
  @spec withdraw_kept_out(Account.t(), Ecto.UUID.t(), Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def withdraw_kept_out(%Account{id: account_id} = account, org_id, node_id) do
    withdraw_live(
      org_id,
      from(s in live_in(org_id), where: s.node_id == ^node_id and s.account_id == ^account_id),
      Commands.actor(account)
    )
  end

  @doc """
  Withdraws every live share of a device in an organisation that an owner,
  `account`, just took it out of, as `withdraw_kept_out/3` does.
  """
  @spec withdraw_taken_out(Account.t(), Ecto.UUID.t(), Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def withdraw_taken_out(%Account{} = account, org_id, node_id) do
    withdraw_live(
      org_id,
      from(s in live_in(org_id), where: s.node_id == ^node_id),
      Commands.actor(account)
    )
  end

  @doc """
  Withdraws every live share of a device that is not among `listed`, the nodes the
  control API listed in the organisation. A port is shared only where the device
  has a place, so it had one and lost it, whether or not that was ever read here.
  Its services there ended with its place, and none comes back with it.
  A share asked for after `asked_at`, which is before that list was asked for, is
  of a place the device has been given since, and is left.
  """
  @spec withdraw_unlisted(Ecto.UUID.t(), [Ecto.UUID.t()], DateTime.t()) :: :ok
  def withdraw_unlisted(org_id, listed, %DateTime{} = asked_at) do
    withdraw_live(
      org_id,
      from(s in live_in(org_id),
        where: s.node_id not in ^listed and s.updated_at < ^asked_at
      ),
      nil
    )

    :ok
  end

  defp live_in(org_id), do: from(s in Share, where: s.org_id == ^org_id and is_nil(s.removed_at))

  # Nothing is locked where there is nothing to withdraw.
  defp withdraw_live(org_id, shares, actor) do
    if Repo.exists?(shares) do
      {:ok, removals} =
        Repo.transact(fn ->
          org = Orgs.lock(org_id)
          {:ok, for(share <- Repo.all(shares), do: withdraw(org, share, actor))}
        end)

      if removals == [], do: [], else: [org_id]
    else
      []
    end
  end

  @doc """
  Commands not sent yet, or whose last answer was a refusal: as
  `SixnetAccounts.Accounts.Closing` cancels an "add", so these may be
  cancelled without anything being left in force.
  """
  def unsent,
    do:
      from(c in Command, where: (c.state == :queued and not c.lost_answer) or c.state == :waiting)

  @doc """
  Withdraws, here, every live share that the account has in the organisation,
  and cancels those not sent yet. The control API withdraws the rest itself as
  the membership ends there, which follows in the lane. Call it holding the
  organisation.
  """
  @spec withdraw_all(Ecto.UUID.t(), Ecto.UUID.t(), DateTime.t()) :: :ok
  def withdraw_all(org_id, account_id, now) do
    Repo.update_all(
      from(s in Share,
        where: s.org_id == ^org_id and s.account_id == ^account_id and is_nil(s.removed_at)
      ),
      set: [removed_at: now, updated_at: now]
    )

    Repo.update_all(
      from(c in unsent(),
        where: c.lane == ^org_id and c.kind == :share_port and c.account_id == ^account_id
      ),
      set: [state: :cancelled, updated_at: now]
    )

    :ok
  end

  @doc """
  Withdraws, here, every live share of a device that is being removed, and
  cancels those not sent yet. Revoking the device there closes the rest.
  """
  @spec withdraw_device(Ecto.UUID.t(), DateTime.t()) :: :ok
  def withdraw_device(node_id, now) do
    Repo.update_all(from(s in Share, where: s.node_id == ^node_id and is_nil(s.removed_at)),
      set: [removed_at: now, updated_at: now]
    )

    Repo.update_all(
      from(c in unsent(),
        where: c.kind == :share_port and fragment("?->>'node_id'", c.body) == ^node_id
      ),
      set: [state: :cancelled, updated_at: now]
    )

    :ok
  end

  @doc """
  Withdraws, here, every live share in an organisation that is closing, and
  cancels those not sent yet. Call it holding the organisation.
  """
  @spec withdraw_org(Ecto.UUID.t(), DateTime.t()) :: :ok
  def withdraw_org(org_id, now) do
    Repo.update_all(from(s in Share, where: s.org_id == ^org_id and is_nil(s.removed_at)),
      set: [removed_at: now, updated_at: now]
    )

    Repo.update_all(
      from(c in unsent(), where: c.lane == ^org_id and c.kind == :share_port),
      set: [state: :cancelled, updated_at: now]
    )

    :ok
  end

  ## Checks

  defp joined(_account, %CliToken{node_id: nil}), do: {:error, :not_joined}

  # A token can be left bound to a node that is another account's by now
  # (`SixnetAccounts.Cli.Devices`). The device is then not this token's to
  # share a port of, or to stop sharing one of, and the token is answered as
  # one bound to no device.
  defp joined(account, %CliToken{node_id: node_id}) do
    anothers =
      from(d in Device,
        where: d.node_id == ^node_id and d.account_id != ^account.id and is_nil(d.removed_at)
      )

    if Repo.exists?(anothers), do: {:error, :not_joined}, else: {:ok, node_id}
  end

  defp place(%{"org" => slug} = params) when is_binary(slug) and slug != "" do
    case port(params["port"]) do
      {:ok, port} -> {:ok, slug, port}
      error -> error
    end
  end

  defp place(_params), do: {:error, :invalid_request}

  defp port(port) when is_integer(port) and port in 1..65_535, do: {:ok, port}

  defp port(port) when is_binary(port) do
    case Integer.parse(port) do
      {port, ""} -> port(port)
      _not_a_port -> {:error, :invalid_request}
    end
  end

  defp port(_other), do: {:error, :invalid_request}

  defp kind(kind) when kind in @kinds, do: {:ok, kind}
  defp kind(_other), do: {:error, :invalid_request}

  defp open(%Org{closed_at: nil}), do: :ok
  defp open(%Org{}), do: {:error, :not_found}

  defp still_member(org, account_id) do
    if Repo.exists?(
         from(m in Orgs.live(), where: m.org_id == ^org.id and m.account_id == ^account_id)
       ),
       do: :ok,
       else: {:error, :not_found}
  end

  # The network is made there, and the person's last "add" or removal there
  # that counts is an "add" that was delivered.
  defp membership_in_force(%Org{prefix: nil}, _account_id), do: {:error, :org_not_ready}

  defp membership_in_force(%Org{id: id}, account_id) do
    last =
      Repo.one(
        from(c in Command,
          where: c.lane == ^id and c.account_id == ^account_id,
          where: c.kind in [:add_member, :remove_member],
          where: c.state not in [:cancelled, :refused],
          order_by: [desc: c.seq],
          limit: 1,
          select: {c.kind, c.state}
        )
      )

    if last == {:add_member, :delivered}, do: :ok, else: {:error, :org_not_ready}
  end

  # As the events consumer last read it, or else as the control API has it
  # now, since that can be ahead of the events.
  defp addressed(org, node_id) do
    if Repo.exists?(
         from(a in DeviceAddress, where: a.org_id == ^org.id and a.node_id == ^node_id)
       ) do
      :ok
    else
      case Devices.read_node(org.id, node_id) do
        {:ok, %{"address" => address}} when is_binary(address) -> :ok
        {:ok, _no_address} -> {:error, :device_not_in_org}
        {:error, :not_found} -> {:error, :device_not_in_org}
        {:error, :unknown} -> {:error, :retry}
      end
    end
  end

  defp live_share(org_id, node_id, port) do
    Repo.one(
      from(s in Share,
        where: s.org_id == ^org_id and s.node_id == ^node_id and s.port == ^port,
        where: is_nil(s.removed_at)
      )
    )
  end

  defp unsent_share(share) do
    Repo.one(
      from(c in share_commands(share),
        where: c.state in ^Command.unfinished() and is_nil(c.first_sent_at),
        order_by: [desc: c.seq],
        limit: 1
      )
    )
  end

  defp share_commands(%Share{id: id, org_id: org_id}) do
    from(c in Command,
      where: c.lane == ^org_id and c.kind == :share_port,
      where: fragment("?->>'share_id'", c.body) == ^id
    )
  end

  defp unfinished_unshare(org_id, node_id, port) do
    Repo.one(
      from(c in Command,
        where: c.lane == ^org_id and c.kind == :unshare_port,
        where: c.state in ^Command.unfinished(),
        where: fragment("?->>'node_id'", c.body) == ^node_id,
        where: fragment("(?->>'port')::int", c.body) == ^port,
        order_by: [desc: c.seq],
        limit: 1
      )
    )
  end

  ## How one stands

  @typedoc """
  What became of a command, once its lane has been delivered for a while:

    * `:in_force` - delivered, or there was nothing to send;
    * `:taking_effect` - still on its way;
    * `{:refused, reason}` - the control API refused it for good.
  """
  @type outcome :: :in_force | :taking_effect | {:refused, error() | :kind_not_allowed}

  @spec outcome(Command.t() | nil) :: outcome()
  def outcome(nil), do: :in_force

  def outcome(%Command{id: id}) do
    case Repo.get!(Command, id) do
      %Command{state: :delivered} -> :in_force
      %Command{state: :refused, last_answer: answer} -> {:refused, refusal(answer)}
      %Command{state: :cancelled} -> :taking_effect
      %Command{} -> :taking_effect
    end
  end

  defp refusal(%{"error" => "port_taken"}), do: :port_taken
  defp refusal(%{"error" => "kind_not_allowed"}), do: :kind_not_allowed

  # `node_not_active`, `service_removed`, or not found: the device has no active address/service there.
  defp refusal(_answer), do: :device_not_in_org

  ## Reading what is in force

  @typedoc "A port shared in an organisation, as the control API has it now."
  @type live :: %{
          org_id: Ecto.UUID.t(),
          slug: String.t(),
          name: String.t(),
          port: pos_integer(),
          kind: String.t()
        }

  @doc """
  Each of the account's networked organisations' nodes, as the control API
  lists them now, by organisation id. One it does not answer for is left out.
  """
  @spec listings(Account.t()) :: %{Ecto.UUID.t() => [map()]}
  def listings(%Account{id: id}) do
    Repo.all(
      from(o in Org,
        join: m in Membership,
        on: m.org_id == o.id and is_nil(m.ended_at),
        where: m.account_id == ^id and is_nil(o.closed_at) and not is_nil(o.prefix),
        select: o.id
      )
    )
    |> Task.async_stream(&{&1, nodes(&1)}, timeout: @read_ms + 1_000, on_timeout: :kill_task)
    |> Enum.flat_map(fn
      {:ok, {org_id, {:ok, nodes}}} -> [{org_id, nodes}]
      _no_answer -> []
    end)
    |> Map.new()
  end

  defp nodes(org_id) do
    case Client.call(%{method: :get, path: "/networks/#{org_id}/nodes"}, timeout_ms: @read_ms) do
      {:ok, %Answer{status: 200, body: %{"nodes" => nodes}}} when is_list(nodes) -> {:ok, nodes}
      _other -> :error
    end
  end

  @doc """
  The ports each of these devices shares, by node id, from `listings/1`:
  each approved service of a kind a person's device may have.
  """
  @spec live(%{Ecto.UUID.t() => [map()]}, [Ecto.UUID.t()]) :: %{Ecto.UUID.t() => [live()]}
  def live(listings, node_ids) do
    orgs =
      Repo.all(from(o in Org, where: o.id in ^Map.keys(listings)))
      |> Enum.sort_by(&{not &1.personal, &1.name, &1.id})

    for org <- orgs,
        %{"node_id" => node, "services" => services} when is_list(services) <- listings[org.id],
        node in node_ids,
        %{"port" => port, "kind" => kind, "state" => "approved"} <- services,
        kind in @kinds do
      {node, %{org_id: org.id, slug: org.slug, name: org.name, port: port, kind: kind}}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end
end
