defmodule SixnetAccounts.Control.Reconcile do
  @moduledoc """
  What an operator does when the control API is not what we left.

  `report/0` looks, and changes nothing. `run/1` replaces every unfinished
  command with the state as it is now, once for each account and organisation,
  and lets the service send again. Nothing is replayed, so somebody who left
  and came back gets one "add" and no removal.

  Within each lane removals go first: a restore that brought somebody back is
  corrected before anything is opened. "Not found" is success for each of
  these removals. What the control API has that we do not know of is reported
  and left alone.

  Shares are kept as they are here, whatever was still on its way: one that
  was withdrawn is closed, unless its port has been shared again since, and
  each one that is live is opened again after its owner's "add", so that
  neither an unsent `unshare` nor an unsent `share` is lost with its command.
  Opening one that is already open changes nothing there.
  """

  import Ecto.Query
  import SixnetAccounts.Control.Clock

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Alarm
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.Lane
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Share
  alias SixnetAccounts.Repo

  @type report :: %{
          tenant_id: Ecto.UUID.t() | nil,
          tenant: :ok | {:error, String.t()},
          paused: String.t() | nil,
          networks_made: non_neg_integer(),
          networks_found: non_neg_integer(),
          missing_networks: [Ecto.UUID.t()],
          unknown_nodes: [%{node_id: String.t(), network_id: Ecto.UUID.t()}],
          removed_devices_active: [Ecto.UUID.t()],
          unfinished_commands: non_neg_integer(),
          unanswered: [String.t()]
        }

  ## Looking

  @doc """
  Compares the control API with what we have. Memberships are not compared,
  because it cannot list them.
  """
  @spec report() :: report()
  def report do
    # A report writes nothing: not the state row, and not the tenant. Where no
    # tenant is recorded yet it shows the one the credential names, which is
    # the one that would be.
    state = State.read()
    tenant = State.compare_tenant()

    report = %{
      tenant_id: state.tenant_id || credential_tenant(),
      tenant: tenant,
      paused: state.paused_at && state.paused_reason,
      networks_made: 0,
      networks_found: 0,
      missing_networks: [],
      unknown_nodes: [],
      removed_devices_active: [],
      unfinished_commands:
        Repo.aggregate(from(c in Command, where: c.state in ^Command.unfinished()), :count),
      unanswered: []
    }

    if tenant == :ok, do: compare(report), else: report
  end

  defp credential_tenant do
    case Client.tenant_id() do
      {:ok, tenant_id} -> tenant_id
      :error -> nil
    end
  end

  defp compare(report) do
    made = Repo.all(from(o in Org, where: not is_nil(o.prefix), order_by: o.id, select: o.id))

    seen =
      Enum.reduce(made, %{report | networks_made: length(made)}, fn org_id, report ->
        case read("/networks/#{org_id}") do
          {:ok, %{"id" => ^org_id}} ->
            report |> Map.update!(:networks_found, &(&1 + 1)) |> compare_nodes(org_id)

          :not_found ->
            Map.update!(report, :missing_networks, &(&1 ++ [org_id]))

          other ->
            no_answer(report, org_id, other)
        end
      end)

    Map.update!(seen, :removed_devices_active, &Enum.uniq/1)
  end

  defp compare_nodes(report, org_id) do
    case read("/networks/#{org_id}/nodes") do
      {:ok, %{"nodes" => nodes}} when is_list(nodes) ->
        theirs = for %{"owner" => %{"kind" => "user"}} = node <- nodes, do: node
        owners = known(Account, :id, Enum.map(theirs, & &1["owner"]["id"]))

        unknown =
          for node <- theirs, node["owner"]["id"] not in owners do
            %{node_id: node["node_id"], network_id: org_id}
          end

        removed =
          from(d in Device, where: not is_nil(d.removed_at))
          |> known(:node_id, Enum.map(theirs, & &1["node_id"]))

        report
        |> Map.update!(:unknown_nodes, &(&1 ++ unknown))
        |> Map.update!(:removed_devices_active, &(&1 ++ removed))

      other ->
        no_answer(report, org_id, other)
    end
  end

  defp known(query, field, ids),
    do: Repo.all(from(r in query, where: field(r, ^field) in ^ids, select: field(r, ^field)))

  defp no_answer(report, org_id, why) do
    why =
      case why do
        {:error, {:paused, reason}} -> reason
        {:error, reason} -> to_string(reason)
        {:ok, _unexpected} -> "not recognised"
        :not_found -> "not found"
        {:status, status} -> "answered #{status}"
      end

    Map.update!(report, :unanswered, &(&1 ++ ["#{org_id}: #{why}"]))
  end

  defp read(path) do
    case Client.call(%{method: :get, path: path}, while_paused: true) do
      {:ok, %Answer{status: 200, body: %{} = body}} -> {:ok, body}
      {:ok, %Answer{status: 404, error: "not_found"}} -> :not_found
      {:ok, %Answer{status: status}} -> {:status, status}
      error -> error
    end
  end

  ## Repairing

  @doc """
  Replaces every unfinished command with the state as it is now, and resumes.

  `tenant_id` is the operator's confirmation of which tenant this is. Refused,
  with the reason, unless the service is paused, the tenant is that one, and
  the control API answered for every network we made and knows at least one.
  """
  @spec run(String.t()) :: {:ok, commands :: non_neg_integer()} | {:error, String.t()}
  def run(tenant_id) do
    report = report()

    cond do
      report.paused == nil ->
        {:error, "the service is not paused: run pause_control/1 first"}

      match?({:error, _reason}, report.tenant) ->
        {:error, elem(report.tenant, 1)}

      report.tenant_id != tenant_id ->
        {:error, "this service's tenant is not #{inspect(tenant_id)}"}

      report.unanswered != [] ->
        {:error, "the control API did not answer for #{length(report.unanswered)} networks"}

      report.networks_made > 0 and report.networks_found == 0 ->
        {:error, "the control API knows none of the networks we made"}

      true ->
        replace()
    end
  end

  defp replace do
    Repo.transact(
      fn ->
        # Whoever is changing an account or an organisation holds one of its
        # rows. This waits for them and keeps the next ones out, so that what
        # is read below is what they left.
        Repo.query!("LOCK TABLE accounts, orgs IN EXCLUSIVE MODE")

        if working?() do
          {:error, "a call is still being made: try again in a minute"}
        else
          cancel_unfinished()
          written = Enum.sum_by(networked_orgs(), &org/1) + people()
          resume()
          Alarm.sound(:control_reconciled, commands: written)
          {:ok, written}
        end
      end,
      timeout: :infinity
    )
  end

  defp working?, do: Repo.exists?(from(l in Lane, where: l.lease_expires_at >= db_now()))

  defp cancel_unfinished do
    Repo.update_all(from(c in Command, where: c.state in ^Command.unfinished()),
      set: [state: :cancelled, updated_at: DateTime.utc_now()]
    )

    # A worker that stopped answering and wakes up now finds its lane gone.
    Repo.update_all(Lane,
      set: [lease_token: nil, lease_expires_at: nil, stopped_at: nil, stopped_reason: nil]
    )
  end

  defp resume do
    # The events are read again from the beginning: after a restore the cursor
    # may be past the last of them. Reading one twice does no harm. Whoever was
    # reading them loses its lease, as each lane's worker does, so that a read
    # begun before the pause cannot write what it found after this.
    Repo.update_all(from(s in State, where: s.id == 1),
      set: [
        paused_at: nil,
        paused_reason: nil,
        cursor: 0,
        anchor: nil,
        consumer_token: nil,
        consumer_expires_at: nil,
        updated_at: DateTime.utc_now()
      ]
    )
  end

  # An organisation whose network was never asked for is not known there, and
  # asking now would use up a prefix for nothing.
  defp networked_orgs,
    do: Repo.all(from(o in Org, where: not is_nil(o.network_requested_at), order_by: o.id))

  # Everything about one organisation, as one lane.
  defp org(org) do
    members =
      Repo.all(
        from(m in Membership,
          join: a in Account,
          on: a.id == m.account_id,
          where: m.org_id == ^org.id,
          group_by: a.id,
          order_by: a.id,
          select: {a, fragment("bool_or(? IS NULL)", m.ended_at)}
        )
      )

    {live, gone} =
      Enum.split_with(members, fn {account, live?} -> live? and account.state == :active end)

    removed =
      for({account, _live?} <- gone, do: Commands.remove_member(org, account.id, nil, opts())) ++
        for(device <- removed_devices(org), do: Commands.remove_device(org, device, nil, opts())) ++
        for(share <- withdrawn_shares(org), do: Commands.unshare_port(org, share, nil, opts()))

    rest =
      if org.closed_at do
        [Commands.close_network(org, nil, opts())]
      else
        [Commands.put_network(org, nil, opts())] ++
          for({account, _live?} <- live, do: Commands.add_member(org, account, nil, opts())) ++
          for(
            share <- live_shares(org, Enum.map(live, &elem(&1, 0).id)),
            do: Commands.share_port(org, share, nil, opts())
          )
      end

    length(removed) + length(rest)
  end

  # A device is revoked through its owner's personal organisation.
  defp removed_devices(%Org{personal: false}), do: []

  defp removed_devices(%Org{id: id}) do
    Repo.all(
      from(d in Device,
        join: m in Membership,
        on: m.account_id == d.account_id and m.org_id == ^id,
        where: not is_nil(d.removed_at),
        distinct: true,
        order_by: d.node_id
      )
    )
  end

  # One that was withdrawn and not yet closed there would otherwise be lost
  # with its command, and the port left open. The control API has one service
  # for each port of a device, so a port that has been shared again since is
  # left alone: removing the old share's service would close the new one.
  defp withdrawn_shares(%Org{id: id}) do
    shared_now =
      from(s in Share,
        where: s.org_id == ^id and is_nil(s.removed_at),
        where: s.node_id == parent_as(:share).node_id and s.port == parent_as(:share).port
      )

    Repo.all(
      from(s in Share,
        as: :share,
        where: s.org_id == ^id and not is_nil(s.removed_at) and not exists(shared_now),
        distinct: [s.node_id, s.port],
        order_by: [s.node_id, s.port, desc: s.id]
      )
    )
  end

  # The live shares of live members, on devices not removed. One whose
  # `share` was not sent, or not answered, would otherwise be lost with its
  # command, and the port left closed while it shows as shared here.
  defp live_shares(%Org{id: id}, members) do
    removed =
      from(d in Device,
        where: d.node_id == parent_as(:share).node_id and not is_nil(d.removed_at)
      )

    Repo.all(
      from(s in Share,
        as: :share,
        where: s.org_id == ^id and is_nil(s.removed_at) and s.account_id in ^members,
        where: not exists(removed),
        order_by: [s.node_id, s.port]
      )
    )
  end

  # Those who have left 6net, after each of their memberships. One still
  # closing is among them even if the control API never heard of it: its
  # removal is what finishes its closing.
  defp people do
    networked =
      from(m in Membership,
        join: o in Org,
        on: o.id == m.org_id,
        where: m.account_id == parent_as(:account).id and not is_nil(o.network_requested_at)
      )

    gone =
      Repo.all(
        from(a in Account,
          as: :account,
          where: a.state == :closing or (a.state == :closed and exists(networked)),
          order_by: a.id,
          select: a.id
        )
      )

    Enum.each(gone, &Commands.remove_person(&1, nil, opts()))
    length(gone)
  end

  defp opts, do: [reconciling: true]
end
