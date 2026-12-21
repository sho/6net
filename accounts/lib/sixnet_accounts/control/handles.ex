defmodule SixnetAccounts.Control.Handles do
  @moduledoc """
  Backfills canonical email handles (`PUT /people/:id`) to the control API for
  existing active accounts that belong to at least one networked organisation.

  New memberships already send `handle` via `SixnetAccounts.Control.Commands.add_member/4`.
  This module lets an operator bring pre-existing accounts up to date without
  pausing the service or running a full reconciliation, so email selectors in
  HuJSON access policies resolve for everyone.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs.Membership
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Repo

  @type summary :: %{
          dry_run: boolean(),
          total: non_neg_integer(),
          synced: non_neg_integer(),
          failed: [%{account_id: Ecto.UUID.t(), reason: term()}]
        }

  @doc """
  Syncs `label` and `handle` (`email`) to the control API for every active
  account with an email address and at least one live membership in an open
  organisation whose network has been requested.

  Options:
    * `:dry_run` — when `true`, counts accounts that would be synced without
      making any HTTP calls. Defaults to `false`.
  """
  @spec sync_all(keyword()) :: {:ok, summary()} | {:error, {:paused, String.t()}}
  def sync_all(opts \\ []) do
    opts = Keyword.validate!(opts, dry_run: false)
    accounts = eligible_accounts()

    if opts[:dry_run] do
      {:ok, %{dry_run: true, total: length(accounts), synced: 0, failed: []}}
    else
      with :ok <- State.admit() do
        {synced, failed} =
          Enum.reduce(accounts, {0, []}, fn account, {ok_count, errs} ->
            case sync_one(account) do
              :ok -> {ok_count + 1, errs}
              {:error, reason} -> {ok_count, [%{account_id: account.id, reason: reason} | errs]}
            end
          end)

        {:ok,
         %{
           dry_run: false,
           total: length(accounts),
           synced: synced,
           failed: Enum.reverse(failed)
         }}
      end
    end
  end

  defp eligible_accounts do
    Repo.all(
      from(a in Account,
        join: m in Membership,
        on: m.account_id == a.id and is_nil(m.ended_at),
        join: o in Org,
        on: o.id == m.org_id and not is_nil(o.network_requested_at) and is_nil(o.closed_at),
        where: a.state == :active and not is_nil(a.email),
        distinct: a.id,
        order_by: a.id
      )
    )
  end

  defp sync_one(%Account{id: id, label: label, email: email}) do
    req = %{
      method: :put,
      path: "/people/#{id}",
      body: %{"label" => label, "handle" => email},
      key: idempotency_key(id, label, email)
    }

    case Client.call(req) do
      {:ok, %Answer{status: status, body: %{"id" => ^id}}} when status in [200, 201] ->
        :ok

      {:ok, %Answer{status: status, error: error}} ->
        {:error, {:status, status, error}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp idempotency_key(id, label, email) do
    digest =
      :crypto.hash(:sha256, "#{label}\0#{email}")
      |> binary_part(0, 12)
      |> Base.url_encode64(padding: false)

    "handle:#{id}:#{digest}"
  end
end
