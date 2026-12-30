defmodule SixnetAccounts.RateLimit do
  @moduledoc """
  Limits on what one address, caller or account may do in an hour or a day.

  They are counted in Postgres, so a restart does not clear them and two
  instances share them. Each thing that counts is a row, and a limit looks at
  the rows of the time behind it, so there is no moment at which a full limit
  becomes an empty one. What was refused is not counted.
  """

  import Ecto.Query

  alias SixnetAccounts.Repo

  @limits %{
    sign_in_mail_to_address: {5, 3_600},
    sign_in_mail_by_caller: {20, 3_600},
    failed_attempt_by_caller: {30, 3_600},
    invite_mail_by_account: {20, 86_400},
    cli_login_by_caller: {20, 3_600},
    wrong_device_code_by_account: {10, 600},
    wrong_device_code_everyone: {1_000, 3_600},
    node_withdrawal_by_caller: {10, 600},
    # One every ten seconds for ten minutes, or sixty at once: more than a
    # person picks two devices and a port, and each has the control API read
    # the whole network.
    access_check_by_account: {60, 600}
  }

  @type refusal :: {:error, {:rate_limited, retry_after_seconds :: pos_integer()}}

  @doc "Counts one against the limit, or refuses it when the limit is reached."
  @spec hit(atom(), String.t()) :: :ok | refusal()
  def hit(limit, subject) when is_map_key(@limits, limit) do
    {:ok, result} =
      Repo.transact(fn ->
        # One at a time for each subject, so two calls at once cannot both
        # take the last place.
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))", [
          "rate:#{limit}:#{subject}"
        ])

        result = check(limit, subject)

        if result == :ok do
          row = %{limit: to_string(limit), subject: subject, at: DateTime.utc_now()}
          Repo.insert_all("rate_hits", [row])
        end

        {:ok, result}
      end)

    result
  end

  @doc "Whether the limit has room, without counting anything against it."
  @spec check(atom(), String.t()) :: :ok | refusal()
  def check(limit, subject) when is_map_key(@limits, limit) do
    {most, seconds} = Map.fetch!(@limits, limit)
    now = DateTime.utc_now()
    since = DateTime.add(now, -seconds)

    hits =
      Repo.all(
        from(h in "rate_hits",
          where: h.limit == ^to_string(limit) and h.subject == ^subject and h.at > ^since,
          order_by: [desc: h.at],
          limit: ^most,
          select: type(h.at, :utc_datetime_usec)
        )
      )

    if length(hits) < most do
      :ok
    else
      # There is room again when the oldest of them is old enough.
      wait = hits |> List.last() |> DateTime.add(seconds) |> DateTime.diff(now)
      {:error, {:rate_limited, max(wait, 1)}}
    end
  end

  @doc "Deletes what no limit looks back to any more, each by its own length."
  @spec prune() :: non_neg_integer()
  def prune do
    now = DateTime.utc_now()

    Enum.sum_by(@limits, fn {limit, {_most, seconds}} ->
      before = DateTime.add(now, -seconds)

      {deleted, _rows} =
        Repo.delete_all(
          from(h in "rate_hits", where: h.limit == ^to_string(limit) and h.at < ^before)
        )

      deleted
    end)
  end
end
