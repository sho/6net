defmodule SixnetAccounts.Cli.DeviceExpiry do
  @moduledoc """
  A device's sign-in lapses 180 days after its person last signed in on it
  (`DEVICE_SIGN_IN_DAYS`), and `6net login` on the device renews it.

  ## What lapses

  Two things, at the same time:

    * **The device's place in its person's networks.** That is the control
      API's: this service's claim on the device has an expiry there, and past
      it the device is out of every network of ours until the claim is
      renewed. Nothing of it is removed, so it comes back with the addresses
      and names it had.
    * **The CLI token bound to the device.** That is ours: `expired?/1` is
      read at every use of a token (`SixnetAccounts.Cli.Tokens.authenticate/1`),
      and a token whose device has lapsed is refused. Whoever holds a lost
      laptop's saved token cannot read or change the account with it.

  ## Renewing

  Only a login that the device's person approved in a signed-in browser
  renews: `renew/2` is called as that login's token is issued
  (`SixnetAccounts.Cli.Tokens.issue/2`), in its transaction. A saved token
  renews nothing. The login needs no token of its own, so a lapsed device can
  always ask for one.

  A renewal never moves the time earlier. Where the period has been made
  shorter since the device last signed in, and the time it has is later than
  a full period from now, the login leaves that time as it is: nobody is cut
  off before a date they were shown. The shorter period is the device's from
  the first login at which it gives the later time.

  ## Where the time is kept

  Here, in `devices.sign_in_expires_at`, which is what a token is checked
  against, and in the control API, which is what the network goes by. Every
  device has one: the column takes no null. A time decided here is written
  with `sign_in_expiry_send` set, and `deliver/1` sends it: at once after a
  login, and each minute for whatever is left
  (`SixnetAccounts.Cli.DeviceExpiryWorker`).

  A new device is given its expiry by the control API as it joins: the
  enrolment asks for one (`claim_expires_in/0`), and the events reader keeps
  what the node list says. One that joined with none is given the full period
  from when it is first seen, and so is a row written by a release that does
  not know of expiry (the columns' defaults).

  ## What is sent, and what counts as sent

  `PUT /nodes/:node_id/claim-expiry` with the time, which is an instant and
  not a length: sent late, it still lapses the claim when it should, and one
  that has passed lapses it at once.

    * `:set` is a first expiry, for a claim the control API holds none for. It
      is sent with `if_none`, which the control API takes only while the claim
      still has none. So a first expiry that arrives late cannot replace a
      renewal made since.
    * `:extend` is a renewal, sent plainly: the control API only moves an
      expiry later, so a late repeat of an old one changes nothing.

  The time is sent until the control API answers that the claim holds **that
  time**. Nothing else clears `sign_in_expiry_send`: an answer that the claim
  has no expiry is a failure, and the time is sent again as a first expiry.
  The time kept here never changes because of an answer.

  One delivery makes two calls at most: the kind the row says, and another
  kind once if the answer calls for it. What is not confirmed by then waits
  for the next pass.

  ## A later time there than here

  The time kept here is the one a sign-in goes by. Nothing this service does
  leaves the control API holding a later one: a renewal never moves a time
  earlier. So a later time there was put there by something else, and the
  claim is brought down to ours: the same call with `shorten`, which is the
  control API's word for a time that is meant to be earlier. It is logged with
  the device's node id.

  If the control API then answers that it has not: it keeps the later time,
  holds none, or refuses, the alarm `device_expiry_not_shortened` sounds with
  the node id, once: the row is marked (`sign_in_shorten_refused_at`), and the
  mark is cleared when the control API next confirms the device's expiry. The
  call is made again each minute meanwhile, as for anything unconfirmed. A
  call that got no answer sounds nothing of its own: it is counted with
  whatever else was not delivered, and the next pass finds the later time
  again and asks again.

  ## One delivery of a device at a time

  A call that shortens is not safe to arrive late. If a login renewed the
  device while one was on its way, and that login's renewal reached the
  control API first, the late call would bring the claim down to the time the
  device had before, with nothing left here to send. So a delivery takes a
  lock of its device's (`pg_advisory_xact_lock`), and reads the row again
  under it: the worker's pass and a login's own delivery take turns, and the
  second sends what the row says once the first is done. The lock is held for
  the calls a delivery makes, two at most.

  ## Cutting sign-ins down

  `cut/2` is the one thing that moves a time earlier, and an operator asks for
  it (`SixnetAccounts.Release.cut_sign_ins/2`): every device whose sign-in
  runs later than the given number of days from now is given that time, to be
  sent. The control API then holds the later one, and is asked to shorten as
  above. It cuts people off before the date they were shown, on purpose.

  The control API answers an idempotency key it has seen from its record of
  that call, which is of the claim as it was then. So a call that got no
  answer is made again under the same key, and is the same call. A call that
  was answered, and not with what confirms it, has shown the claim to be
  other than the call supposed: the row counts it (`sign_in_expiry_call`),
  and the next call has a key the control API has not seen.

  ## When it cannot be sent

  Until the control API confirms a time, its claim on the device may have no
  expiry at all, and an outage has no limit. What is in force meanwhile is the
  time here: the device's token is refused when it passes, whatever the
  control API holds. `waiting/0` counts what is unconfirmed, and how much of
  it has already lapsed here. `/readyz` reports both, and a pass that leaves
  either sounds the alarm `device_expiry_undelivered`.
  """

  import Ecto.Query

  alias SixnetAccounts.Alarm
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Repo

  require Logger

  @days 180
  @read_ms 5_000
  @tries 2
  @batch 200
  # A pass is a minute's job. What it does not reach is first in the next.
  @budget_ms 45_000
  # How long a delivery waits for another of the same device: its two calls,
  # and those of a login or two before it.
  @lock_ms 60_000

  @doc "How long a sign-in lasts, in days."
  @spec days() :: pos_integer()
  def days, do: Application.get_env(:sixnet_accounts, __MODULE__, [])[:days] || @days

  @doc "The same in seconds: what an enrolment asks the control API for."
  @spec claim_expires_in() :: pos_integer()
  def claim_expires_in, do: days() * 86_400

  @doc "When a sign-in made at `now` lapses."
  @spec lapses_at(DateTime.t()) :: DateTime.t()
  def lapses_at(%DateTime{} = now), do: DateTime.add(now, days(), :day)

  @doc "Whether the device's sign-in has lapsed. One with no expiry, or that is not known here, has not."
  @spec expired?(Ecto.UUID.t()) :: boolean()
  def expired?(node_id) do
    Repo.exists?(
      from(d in Device,
        where: d.node_id == ^node_id and is_nil(d.removed_at),
        where: d.sign_in_expires_at <= ^DateTime.utc_now()
      )
    )
  end

  @doc "Whether a sign-in that lapses at `expires_at` has. One that never lapses has not."
  @spec lapsed?(DateTime.t() | nil, DateTime.t()) :: boolean()
  def lapsed?(nil, _now), do: false
  def lapsed?(%DateTime{} = expires_at, now), do: DateTime.compare(expires_at, now) != :gt

  @doc """
  Renews the device's sign-in from `now`, to be sent, unless it already runs
  to a later time: then nothing is changed and nothing is sent. Call it in the
  transaction that issues the login's token, for a device of the account's.
  """
  @spec renew(Ecto.UUID.t(), DateTime.t()) :: :ok
  def renew(node_id, %DateTime{} = now) do
    true = Repo.in_transaction?()

    lapses_at = lapses_at(now)

    # Only to a later time. A first expiry not yet confirmed stays a first
    # expiry: the claim may have none.
    Repo.update_all(
      from(d in Device,
        where: d.node_id == ^node_id and is_nil(d.removed_at),
        where: d.sign_in_expires_at < ^lapses_at,
        update: [
          set: [
            sign_in_expires_at: ^lapses_at,
            sign_in_expiry_send:
              fragment("CASE WHEN ? = 'set' THEN 'set' ELSE 'extend' END", d.sign_in_expiry_send),
            updated_at: ^now
          ]
        ]
      ),
      []
    )

    :ok
  end

  @doc """
  Sends the device's expiry to the control API, if it has one to send.

    * `:ok` - there was nothing to send, or the control API now holds it;
    * `:gone` - the control API has no device of ours by that id, or it is not
      a person's, and nothing more will be sent;
    * `:unknown` - it was not confirmed, and it will be sent again.
  """
  @spec deliver(Ecto.UUID.t()) :: :ok | :gone | :unknown
  def deliver(node_id) do
    {:ok, result} =
      Repo.transact(fn ->
        :ok = lock_delivery(node_id)

        # Read under the lock: what another delivery left to send, if anything.
        case Repo.one(unsent() |> where([d], d.node_id == ^node_id)) do
          nil -> {:ok, :ok}
          %Device{} = device -> {:ok, send_expiry(device)}
        end
      end)

    result
  end

  # One delivery of a device at a time, until the transaction ends. It may
  # wait for another delivery's calls, so it is given longer than a query is.
  defp lock_delivery(node_id) do
    Repo.query!(
      "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
      ["sign-in delivery:" <> node_id],
      timeout: @lock_ms
    )

    :ok
  end

  @doc """
  Brings every sign-in that runs later than `days` from now down to that, to
  be sent, and answers how many: for an operator, after a compromise. With an
  account's id, only that account's devices. It is one statement.

  This is the only thing that moves a sign-in earlier. A login after it
  renews for the full period, as any login does.
  """
  @spec cut(non_neg_integer(), Ecto.UUID.t() | nil) :: non_neg_integer()
  def cut(days, account_id \\ nil) when is_integer(days) and days >= 0 do
    now = DateTime.utc_now()
    at = DateTime.add(now, days, :day)

    later =
      from(d in Device, where: is_nil(d.removed_at) and d.sign_in_expires_at > ^at)

    later = if account_id, do: where(later, [d], d.account_id == ^account_id), else: later

    # A first expiry not yet confirmed stays a first expiry, as in `renew/2`.
    {count, _rows} =
      Repo.update_all(
        from(d in later,
          update: [
            set: [
              sign_in_expires_at: ^at,
              sign_in_expiry_send:
                fragment(
                  "CASE WHEN ? = 'set' THEN 'set' ELSE 'extend' END",
                  d.sign_in_expiry_send
                ),
              updated_at: ^now
            ]
          ]
        ),
        []
      )

    count
  end

  @doc """
  Sends everything that is waiting, the one not tried for longest first, each
  once. One that is refused or gets no answer does not stop the rest: it goes
  to the back, and the next pass begins with whatever this one did not reach
  in `:budget_ms`. So no device waits behind another for ever.

  Answers how many were confirmed, how many were tried and not, and what is
  still waiting, and sounds the alarm if any was not confirmed or any that
  waits has already lapsed here.
  """
  @spec deliver_waiting(keyword()) :: %{
          sent: non_neg_integer(),
          failed: non_neg_integer(),
          waiting: non_neg_integer(),
          lapsed: non_neg_integer()
        }
  def deliver_waiting(opts \\ []) do
    until = System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, @budget_ms)
    {sent, failed} = pass(DateTime.utc_now(), until, {0, 0})
    %{unsent: waiting, lapsed: lapsed} = waiting()

    if failed > 0 or lapsed > 0,
      do:
        Alarm.sound(:device_expiry_undelivered, failed: failed, waiting: waiting, lapsed: lapsed)

    %{sent: sent, failed: failed, waiting: waiting, lapsed: lapsed}
  end

  # Whatever a try does to a row takes it out of `before`: confirmed and
  # refused rows are written, and so is one a login has renewed meanwhile.
  # One that another delivery confirmed while this waited its turn has
  # nothing left to send, and counts as sent.
  defp pass(before, until, counts) do
    batch =
      unsent()
      |> where([d], d.updated_at < ^before)
      |> order_by([d], asc: d.updated_at, asc: d.node_id)
      |> limit(@batch)
      |> Repo.all()

    {counts, in_time?} =
      Enum.reduce_while(batch, {counts, true}, fn device, {{sent, failed}, true} ->
        cond do
          System.monotonic_time(:millisecond) >= until -> {:halt, {{sent, failed}, false}}
          deliver(device.node_id) == :unknown -> {:cont, {{sent, failed + 1}, true}}
          true -> {:cont, {{sent + 1, failed}, true}}
        end
      end)

    if batch == [] or not in_time?, do: counts, else: pass(before, until, counts)
  end

  @doc """
  How many devices' expiries the control API has not confirmed, and how many
  of those have already lapsed here: devices it may still be letting in.
  """
  @spec waiting() :: %{unsent: non_neg_integer(), lapsed: non_neg_integer()}
  def waiting do
    now = DateTime.utc_now()

    Repo.one(
      from(d in unsent(),
        select: %{
          unsent: count(d.node_id),
          lapsed: filter(count(d.node_id), d.sign_in_expires_at <= ^now)
        }
      )
    )
  end

  defp unsent do
    from(d in Device, where: not is_nil(d.sign_in_expiry_send) and is_nil(d.removed_at))
  end

  # At most `@tries` calls for one device in one delivery. An answer that
  # says the claim is not as this kind of call supposes changes the kind, and
  # the other kind is tried once, here. If that is not confirmed either the
  # device is left as it then is for the next pass: a delivery never goes
  # round, whatever it is answered, and a login that waits on one waits for
  # two calls at most.
  defp send_expiry(%Device{} = device) do
    Enum.reduce_while(1..@tries, {device, device.sign_in_expiry_send}, fn try, {device, as} ->
      case send_once(device, as) do
        {:again, %Device{} = changed} when try < @tries ->
          {:cont, {changed, changed.sign_in_expiry_send}}

        {:shorten, %Device{} = counted} when try < @tries ->
          {:cont, {counted, :shorten}}

        {again, %Device{}} when again in [:again, :shorten] ->
          {:halt, not_taken(device, "the control API's answers disagree")}

        result ->
          {:halt, result}
      end
    end)
  end

  # The key is made of what is being sent and of how many answers have not
  # confirmed it. The control API answers a key it has seen from its record
  # of that call: under an old key, a call made after the claim changed would
  # be told of the claim as it was, for ever. A call that got no answer keeps
  # its key, so the control API knows it for the same call. A renewal and a
  # first expiry need no key to be safe to repeat, or to arrive late: a
  # renewal only moves an expiry later, and a first expiry is taken only where
  # there is none. A call that shortens is neither. Arriving after a renewal
  # it would undo it, which is why one delivery of a device is made at a time
  # (`lock_delivery/1`).
  #
  # `as` is the kind of call: the row's own, or `:shorten` for a claim that
  # was found to hold a later time than ours.
  defp send_once(%Device{node_id: node_id, sign_in_expires_at: expires_at} = device, as) do
    at = DateTime.to_iso8601(expires_at)

    call = %{
      method: :put,
      path: "/nodes/#{node_id}/claim-expiry",
      body: Map.merge(%{"expires_at" => at}, flag(as)),
      key: "sign-in:#{node_id}:#{as}:#{at}:#{device.sign_in_expiry_call}"
    }

    case {Client.call(call, timeout_ms: @read_ms), as} do
      {{:ok, %Answer{status: 200, body: %{"claim_expires_at" => held}}}, :shorten} ->
        shortened(device, held(held))

      {{:ok, %Answer{status: 200, body: %{"claim_expires_at" => held}}}, _kind} ->
        confirmed(device, held(held))

      {{:ok, %Answer{status: 404, error: "not_found"}}, _kind} ->
        clear(device)
        :gone

      {{:ok, %Answer{status: 409, error: "not_a_persons_device"}}, _kind} ->
        clear(device)
        :gone

      {{:ok, %Answer{}} = answered, :shorten} ->
        not_shortened(device)
        not_confirmed(device, describe(answered))

      {{:ok, %Answer{}} = answered, _kind} ->
        not_confirmed(device, describe(answered))

      # No answer says nothing of the claim, to a call that shortens as to
      # any other: the next pass asks again, and that answer decides.
      {no_answer, _kind} ->
        not_taken(device, describe(no_answer))
    end
  end

  defp flag(:set), do: %{"if_none" => true}
  defp flag(:extend), do: %{}
  defp flag(:shorten), do: %{"shorten" => true}

  # The control API holds this time: sent.
  defp confirmed(%Device{sign_in_expires_at: ours} = device, %DateTime{} = held) do
    case {DateTime.compare(held, ours), device.sign_in_expiry_send} do
      {:lt, :set} ->
        # It had an earlier one already. Ours is sent as a renewal.
        change(device, :extend)

      {:lt, :extend} ->
        not_confirmed(device, "the control API kept an earlier expiry")

      {:eq, _send} ->
        clear(device)

      {:gt, _send} ->
        later(device, held)
    end
  end

  # It holds none. A renewal does not give a claim its first expiry, so it is
  # sent again as one; a first expiry it did not take is a failure.
  defp confirmed(%Device{sign_in_expiry_send: :extend} = device, nil), do: change(device, :set)

  defp confirmed(%Device{} = device, _none_or_unreadable),
    do: not_confirmed(device, "the control API answered no expiry")

  # It holds a later one, which is not ours: see "A later time there than
  # here". The answer has shown the claim to be other than the call supposed,
  # so it is counted, and the call that follows has a key of its own.
  defp later(%Device{node_id: node_id, sign_in_expires_at: ours} = device, %DateTime{} = held) do
    case Repo.update_all(same(device), inc: [sign_in_expiry_call: 1]) do
      {1, _rows} ->
        Logger.warning(
          "the control API holds a later sign-in expiry for device #{node_id} than here " <>
            "(#{DateTime.to_iso8601(held)} there, #{DateTime.to_iso8601(ours)} here): " <>
            "asking it to shorten"
        )

        {:shorten, %{device | sign_in_expiry_call: device.sign_in_expiry_call + 1}}

      # A login has given the device another time to send meanwhile.
      {0, _rows} ->
        :ok
    end
  end

  # What the control API holds once asked to shorten.
  defp shortened(%Device{node_id: node_id, sign_in_expires_at: ours} = device, held) do
    case held do
      %DateTime{} ->
        case DateTime.compare(held, ours) do
          :eq ->
            Logger.warning("the control API shortened the sign-in expiry of device #{node_id}")
            clear(device)

          :gt ->
            not_shortened(device)
            not_confirmed(device, "the control API kept a later expiry")

          :lt ->
            not_confirmed(device, "the control API kept an earlier expiry")
        end

      _none_or_unreadable ->
        not_shortened(device)
        not_confirmed(device, "the control API answered no expiry")
    end
  end

  # Tells an operator, the first time for this device since its expiry was
  # last confirmed. Only if it is still the time that was sent: a refusal of
  # one a login has since replaced is not a refusal of the device's.
  defp not_shortened(%Device{node_id: node_id} = device) do
    unmarked = from(d in same(device), where: is_nil(d.sign_in_shorten_refused_at))

    case Repo.update_all(unmarked, set: [sign_in_shorten_refused_at: DateTime.utc_now()]) do
      {1, _rows} -> Alarm.sound(:device_expiry_not_shortened, node_id: node_id)
      {0, _rows} -> :ok
    end
  end

  defp held(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> :unreadable
    end
  end

  defp held(other), do: other

  # Only if it is still the time and the kind that were sent: a login since
  # has another to send.
  defp same(%Device{} = device) do
    from(d in Device,
      where: d.node_id == ^device.node_id,
      where: d.sign_in_expires_at == ^device.sign_in_expires_at,
      where: d.sign_in_expiry_send == ^device.sign_in_expiry_send
    )
  end

  defp clear(%Device{} = device) do
    Repo.update_all(same(device),
      set: [
        sign_in_expiry_send: nil,
        sign_in_shorten_refused_at: nil,
        updated_at: DateTime.utc_now()
      ]
    )

    :ok
  end

  # The other kind of call is the one to make. `:ok` if a login has given the
  # device another time to send meanwhile.
  defp change(%Device{} = device, as) do
    now = DateTime.utc_now()

    case Repo.update_all(same(device),
           set: [sign_in_expiry_send: as, updated_at: now],
           inc: [sign_in_expiry_call: 1]
         ) do
      {1, _rows} ->
        call = device.sign_in_expiry_call + 1
        {:again, %{device | sign_in_expiry_send: as, sign_in_expiry_call: call, updated_at: now}}

      {0, _rows} ->
        :ok
    end
  end

  # Answered, and not with what confirms it. The next call is another one.
  defp not_confirmed(%Device{node_id: node_id} = device, why) do
    Repo.update_all(from(d in Device, where: d.node_id == ^node_id),
      inc: [sign_in_expiry_call: 1]
    )

    not_taken(device, why)
  end

  # To the back of those waiting, so that it does not keep the others from
  # being sent.
  defp not_taken(%Device{node_id: node_id}, why) do
    Logger.warning("a device's sign-in expiry was not taken: #{why}")

    Repo.update_all(from(d in Device, where: d.node_id == ^node_id),
      set: [updated_at: DateTime.utc_now()]
    )

    :unknown
  end

  defp describe({:ok, %Answer{} = answer}), do: inspect(Answer.summary(answer))
  defp describe({:error, {:paused, _reason}}), do: "the service is paused"
  defp describe({:error, reason}), do: inspect(reason)
end
