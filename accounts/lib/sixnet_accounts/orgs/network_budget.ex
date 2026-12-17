defmodule SixnetAccounts.Orgs.NetworkBudget do
  @moduledoc """
  How many networks this service may still ask for.

  Every network takes an address prefix that is never given back, from a pool
  that all the control API's clients share. So each one is reserved here,
  against a day's limit, in the transaction that asks for it, and a
  reservation is not returned. An operator is alerted as the day's limit, and
  the number this service may ever make, are used up.
  """

  import Ecto.Query

  alias SixnetAccounts.Alarm
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Repo

  @lifetime_marks [25, 50, 75, 90]
  @day_mark 80

  @doc "Reserves one new network, or says that today's are all taken."
  @spec reserve() :: :ok | {:error, :no_networks_left_today}
  def reserve do
    true = Repo.in_transaction?()
    config = Application.fetch_env!(:sixnet_accounts, __MODULE__)
    per_day = config[:new_networks_per_day]

    # The row is held to the end of the transaction, so reservations happen
    # one at a time and the count below is exact.
    %{rows: rows} =
      Repo.query!(
        """
        INSERT INTO network_days AS d (day, used)
        SELECT $1, 1 WHERE $2::integer > 0
        ON CONFLICT (day) DO UPDATE SET used = d.used + 1 WHERE d.used < $2
        RETURNING used
        """,
        [Date.utc_today(), per_day]
      )

    case rows do
      [[used]] ->
        if reached?(used, per_day, @day_mark),
          do: Alarm.sound(:new_networks_today, used: used, limit: per_day)

        ever =
          Repo.aggregate(from(o in Org, where: not is_nil(o.network_requested_at)), :count) + 1

        most = config[:max_networks]

        for mark <- @lifetime_marks, reached?(ever, most, mark) do
          Alarm.sound(:networks_ever_made, used: ever, limit: most, percent: mark)
        end

        :ok

      [] ->
        {:error, :no_networks_left_today}
    end
  end

  # Whether this one, and not the one before it, got to the mark.
  defp reached?(used, limit, percent),
    do: used * 100 >= limit * percent and (used - 1) * 100 < limit * percent
end
