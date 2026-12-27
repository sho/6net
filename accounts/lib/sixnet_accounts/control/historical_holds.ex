defmodule SixnetAccounts.Control.HistoricalHolds do
  @moduledoc """
  What joined in a hold that was over before devices were set against holds.

  A hold is the window in which join material an ended CLI token asked for
  could still be used, and a device that joins in one is removed
  (`SixnetAccounts.Control.Events`). That began with the release that named
  device claims. A hold that had already ended by then was moved aside by
  its migration (`enrolment_hold_historical_from` and `_until` on the
  account), and nothing is removed because of it: taking a device away for a
  window long past would surprise its owner more than it would protect them.

  So a person decides instead. `report/0` lists each device its account still
  has whose claim was made inside such a window, for an operator to look at
  once after that release is deployed. It reads the control API and our
  database, and changes neither.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Repo

  @typedoc """
  One device to look at. `claimed_at` is when the account came to have it, by
  the control API's clock, and nil where the control API does not say: it
  cannot then be told from one that joined in the window.
  """
  @type device :: %{
          account_id: Ecto.UUID.t(),
          node_id: String.t(),
          enrollment_id: String.t() | nil,
          claimed_at: DateTime.t() | nil,
          hold_from: DateTime.t(),
          hold_until: DateTime.t()
        }

  @type report :: %{
          accounts: non_neg_integer(),
          devices: [device()],
          unanswered: [Ecto.UUID.t()]
        }

  @doc """
  The devices of accounts with a historical hold that joined inside it.

  `accounts` is how many accounts have one. `unanswered` is the accounts
  whose devices the control API did not answer for: run it again for those.
  """
  @spec report() :: report()
  def report do
    held =
      Repo.all(
        from(a in Account,
          join: m in Membership,
          on: m.account_id == a.id,
          join: o in Org,
          on: o.id == m.org_id and o.personal,
          where:
            not is_nil(a.enrolment_hold_historical_from) and
              not is_nil(a.enrolment_hold_historical_until),
          order_by: a.id,
          select: {a, o}
        )
      )

    Enum.reduce(held, %{accounts: length(held), devices: [], unanswered: []}, fn
      {account, personal}, report ->
        case devices(account, personal) do
          {:ok, devices} -> Map.update!(report, :devices, &(&1 ++ devices))
          :unanswered -> Map.update!(report, :unanswered, &(&1 ++ [account.id]))
        end
    end)
  end

  # Every device of a person's is in their personal network. One that is not
  # in force has none.
  defp devices(_account, %Org{prefix: nil}), do: {:ok, []}

  defp devices(account, personal) do
    window = {account.enrolment_hold_historical_from, account.enrolment_hold_historical_until}

    case Client.call(%{method: :get, path: "/networks/#{personal.id}/nodes"}, while_paused: true) do
      {:ok, %Answer{status: 200, body: %{"nodes" => nodes}}} when is_list(nodes) ->
        {:ok,
         for(
           %{"node_id" => node, "owner" => %{"kind" => "user", "id" => owner}} = listed <- nodes,
           owner == account.id,
           claim = Devices.claim(listed),
           within?(claim.registered_at, window),
           do: %{
             account_id: account.id,
             node_id: node,
             enrollment_id: claim.enrollment_id,
             claimed_at: claim.registered_at,
             hold_from: elem(window, 0),
             hold_until: elem(window, 1)
           }
         )}

      # Closed since, or never made: there is nothing in it.
      {:ok, %Answer{status: 404, error: "not_found"}} ->
        {:ok, []}

      _no_answer ->
        :unanswered
    end
  end

  defp within?(nil, _window), do: true
  defp within?(%DateTime{} = at, {from, until}), do: Devices.registered_within?(at, from, until)
end
