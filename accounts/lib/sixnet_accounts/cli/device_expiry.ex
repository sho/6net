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

  ## Where the time is kept

  Here, in `devices.sign_in_expires_at`, which is what a token is checked
  against, and in the control API, which is what the network goes by. A time
  decided here is written with `sign_in_expiry_send` set, and `deliver/1`
  sends it: at once after a login, and each minute for whatever is left
  (`SixnetAccounts.Cli.DeviceExpiryWorker`). The control API answers the
  expiry it now holds, which is kept, so the two agree.

  A new device is given its expiry by the control API as it joins: the
  enrolment asks for one (`claim_expires_in/0`), and the events reader keeps
  what the node list says. One that joined with none is given the full period
  from when it is first seen.

  ## What is sent

  `PUT /nodes/:node_id/claim-expiry` with the time, under a key that names the
  device and the time, so sending it again does nothing. The control API only
  moves an expiry later unless told to `shorten`, and a claim with no expiry
  counts as the latest there is. So a renewal is sent plainly, and a late
  repeat of an old one cannot bring the expiry forward. `shorten` is sent only
  for `:set`: a device the control API holds no expiry for.
  """

  import Ecto.Query

  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Repo

  require Logger

  @days 180
  @read_ms 5_000
  @batch 200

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
  Renews the device's sign-in from `now`, to be sent. Call it in the
  transaction that issues the login's token, for a device of the account's.
  """
  @spec renew(Ecto.UUID.t(), DateTime.t()) :: :ok
  def renew(node_id, %DateTime{} = now) do
    true = Repo.in_transaction?()

    # A device the control API has no expiry for yet still needs `shorten`.
    Repo.update_all(
      from(d in Device,
        where: d.node_id == ^node_id and is_nil(d.removed_at),
        update: [
          set: [
            sign_in_expires_at: ^lapses_at(now),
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

    * `:ok` - there was nothing to send, or it is now in force there;
    * `:gone` - the control API has no device of ours by that id, or it is not
      a person's, and nothing more will be sent;
    * `:unknown` - it did not answer as expected, and it will be sent again.
  """
  @spec deliver(Ecto.UUID.t()) :: :ok | :gone | :unknown
  def deliver(node_id) do
    case Repo.one(unsent() |> where([d], d.node_id == ^node_id)) do
      nil -> :ok
      %Device{} = device -> send_expiry(device)
    end
  end

  @doc "Sends what is waiting, the longest first, and stops at the first that got no answer."
  @spec deliver_waiting() :: :ok
  def deliver_waiting do
    unsent()
    |> order_by([d], asc: d.updated_at, asc: d.node_id)
    |> limit(@batch)
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn device, :ok ->
      if send_expiry(device) == :unknown, do: {:halt, :ok}, else: {:cont, :ok}
    end)
  end

  defp unsent do
    from(d in Device,
      where: not is_nil(d.sign_in_expiry_send) and is_nil(d.removed_at),
      where: not is_nil(d.sign_in_expires_at)
    )
  end

  defp send_expiry(%Device{node_id: node_id, sign_in_expires_at: expires_at} = device) do
    at = DateTime.to_iso8601(expires_at)

    call = %{
      method: :put,
      path: "/nodes/#{node_id}/claim-expiry",
      body: %{"expires_at" => at, "shorten" => device.sign_in_expiry_send == :set},
      key: "sign-in:#{node_id}:#{at}"
    }

    case Client.call(call, timeout_ms: @read_ms) do
      {:ok, %Answer{status: 200, body: %{"claim_expires_at" => held}}} ->
        sent(device, held(held, expires_at))

      {:ok, %Answer{status: 404, error: "not_found"}} ->
        sent(device, expires_at)
        :gone

      {:ok, %Answer{status: 409, error: "not_a_persons_device"}} ->
        sent(device, expires_at)
        :gone

      other ->
        Logger.warning("a device's sign-in expiry was not taken: #{describe(other)}")
        later(device)
        :unknown
    end
  end

  # What the control API holds now, which is later than what was sent if it
  # already held later, and nil if it holds none.
  defp held(nil, _sent), do: nil

  defp held(text, sent) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> sent
    end
  end

  defp held(_other, sent), do: sent

  # Only if it is still the time that was sent: a login since has another to send.
  defp sent(%Device{} = device, held) do
    Repo.update_all(
      from(d in Device,
        where: d.node_id == ^device.node_id,
        where: d.sign_in_expires_at == ^device.sign_in_expires_at,
        where: d.sign_in_expiry_send == ^device.sign_in_expiry_send
      ),
      set: [sign_in_expires_at: held, sign_in_expiry_send: nil, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  # To the back of those waiting, so that one the control API will not take
  # does not keep the others from being sent.
  defp later(%Device{node_id: node_id}) do
    Repo.update_all(from(d in Device, where: d.node_id == ^node_id),
      set: [updated_at: DateTime.utc_now()]
    )
  end

  defp describe({:ok, %Answer{} = answer}), do: inspect(Answer.summary(answer))
  defp describe({:error, {:paused, _reason}}), do: "the service is paused"
  defp describe({:error, reason}), do: inspect(reason)
end
