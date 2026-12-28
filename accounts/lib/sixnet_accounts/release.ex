defmodule SixnetAccounts.Release do
  @moduledoc """
  What an operator runs in a release, where there is no Mix:

      bin/sixnet_accounts eval 'SixnetAccounts.Release.control_report()'

  Each works whether or not the service is running beside it. See "When the
  control API is not what we left" in the README.
  """

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Control.Events
  alias SixnetAccounts.Control.Handles
  alias SixnetAccounts.Control.HistoricalHolds
  alias SixnetAccounts.Control.Reconcile
  alias SixnetAccounts.Control.State

  @app :sixnet_accounts

  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Stops everything that is sent to the control API, until it is reconciled.
  Run it before resuming this service after either database was restored.
  """
  def pause_control(reason) when is_binary(reason) do
    with_repo(fn -> State.pause(reason) end)
    IO.puts("paused: #{reason}")
  end

  @doc "Compares the control API with what we have. Changes nothing."
  def control_report do
    report = with_repo(&Reconcile.report/0)
    IO.puts(inspect(report, pretty: true, limit: :infinity))
    report
  end

  @doc """
  Lists the devices that joined in an enrolment hold which was over before
  devices were set against holds. Nothing is removed because of such a hold,
  so this is for a person to decide by. Changes nothing. Run it once after
  deploying the release that names device claims.
  """
  def historical_hold_report do
    report = with_repo(&HistoricalHolds.report/0)
    IO.puts(inspect(report, pretty: true, limit: :infinity))
    report
  end

  @doc """
  Ends the CLI tokens left bound to devices that were another account's
  already when this release was deployed, and returns how many it ended. Each
  is ended only if the control API says, when asked now, that the device is
  the account's that our row names; the rest are counted and left. Run it
  once after deploying the release that ends such tokens as devices change
  account. Safe to run while the service is up, and to run again.
  """
  def end_left_tokens do
    {ended, left} = with_repo(&Events.end_left_before/0)
    IO.puts("ended: #{ended} tokens; left as they are: #{left}")
    ended
  end

  @doc """
  Replaces every unfinished command with the state as it is now, and resumes.
  Read `control_report/0` first. `tenant_id` is the one it shows.
  """
  def reconcile_control(tenant_id) when is_binary(tenant_id) do
    case with_repo(fn -> Reconcile.run(tenant_id) end) do
      {:ok, written} ->
        IO.puts("resumed: #{written} commands written, which the service now delivers")

      {:error, reason} ->
        raise "Nothing was changed: #{reason}."
    end
  end

  @doc """
  Backfills canonical email handles (`PUT /people/:id`) to the control API for
  every active account in a networked organisation. Safe to run live while the
  service is up; pass `dry_run: true` to preview the count without sending.
  """
  def sync_member_handles(opts \\ []) when is_list(opts) do
    case with_repo(fn -> Handles.sync_all(opts) end) do
      {:ok, %{dry_run: true, total: total} = summary} ->
        IO.puts("dry run: would sync handles for #{total} active member(s)")
        summary

      {:ok, %{total: total, synced: synced, failed: []} = summary} ->
        IO.puts("synced handles for #{synced}/#{total} active member(s)")
        summary

      {:ok, %{total: total, synced: synced, failed: failed}} ->
        raise "Synced #{synced}/#{total} handles; #{length(failed)} failed: #{inspect(failed)}"

      {:error, reason} ->
        raise "Could not sync member handles: #{inspect(reason)}"
    end
  end

  @doc """
  Disables an account, for abuse, by its address or its id. It is closed as a
  deletion is, except that an organisation it owns alone is closed rather
  than refusing, and its address is kept, so that it cannot sign up again.
  The running service delivers what this writes.
  """
  def disable_account(email_or_id) when is_binary(email_or_id) do
    result =
      with_repo(fn ->
        # Only to write the delivery jobs. The running service works them.
        config = Application.fetch_env!(@app, Oban)
        {:ok, _oban} = Oban.start_link(Keyword.merge(config, queues: false, plugins: false))

        with {:ok, id} <- account_id(email_or_id), do: Closing.close(id, :disabled)
      end)

    case result do
      {:ok, lanes} -> IO.puts("disabled: #{length(lanes)} lanes to deliver")
      {:error, reason} -> raise "Nothing was changed: #{inspect(reason)}."
    end
  end

  defp account_id(email_or_id) do
    import Ecto.Query

    query =
      case {Ecto.UUID.cast(email_or_id), SixnetAccounts.Email.canonical(email_or_id)} do
        {{:ok, id}, _email} -> from(a in Account, where: a.id == ^id)
        {:error, {:ok, email}} -> from(a in Account, where: a.email == ^email)
        _neither -> nil
      end

    case query && SixnetAccounts.Repo.one(query) do
      %Account{id: id} -> {:ok, id}
      nil -> {:error, :no_such_account}
    end
  end

  @doc """
  Brings every device's sign-in that runs later than `days` from now down to
  that, for every account, and answers how many.

      bin/sixnet_accounts eval 'SixnetAccounts.Release.cut_sign_ins(7)'

  It cuts people off before the date they were shown, on purpose: for after a
  compromise. `0` lapses every device now. Each device's token is refused from
  the new time at once, and the control API is told within a minute or so by
  the running service. A person signs in again on the device as usual.
  It does not reach a token that is bound to no device yet, or to a device
  this service has no row for. See "Cutting sign-ins down" in the README.
  """
  def cut_sign_ins(days) when is_integer(days) and days >= 0 do
    count = with_repo(fn -> DeviceExpiry.cut(days) end)
    IO.puts("cut: #{count} device(s) now signed in for #{days} day(s) at most")
    count
  end

  @doc """
  `cut_sign_ins/1` for the devices of one account, by its id.

      bin/sixnet_accounts eval 'SixnetAccounts.Release.cut_account_sign_ins(0, "<account id>")'

  The id is required, written as an id is: 36 characters, with its hyphens.
  Anything else raises and cuts nothing: nil, an email address, or sixteen
  characters that could be read as an id's raw bytes. A script that lost its
  account must not cut everyone, and one that passed the wrong thing must not
  be told it cut an account nobody named.
  """
  def cut_account_sign_ins(days, account_id) when is_integer(days) and days >= 0 do
    account_id =
      case is_binary(account_id) and byte_size(account_id) == 36 and Ecto.UUID.cast(account_id) do
        {:ok, id} ->
          id

        _not_an_id ->
          raise(
            ArgumentError,
            "an account id is required, written as an id, got: #{inspect(account_id)}"
          )
      end

    count = with_repo(fn -> DeviceExpiry.cut(days, account_id) end)
    IO.puts("cut: #{count} device(s) of #{account_id} now signed in for #{days} day(s) at most")
    count
  end

  defp with_repo(fun) do
    load_app()
    {:ok, _started} = Application.ensure_all_started(:req)
    {:ok, result, _apps} = Ecto.Migrator.with_repo(SixnetAccounts.Repo, fn _repo -> fun.() end)
    result
  end

  defp repos, do: Application.fetch_env!(@app, :ecto_repos)

  defp load_app do
    # Many platforms require SSL when connecting to the database.
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
