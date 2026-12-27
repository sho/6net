defmodule SixnetAccounts.Control.State do
  @moduledoc """
  Who the control API is to us, and whether we are talking to it.

  Its database may be restored to an earlier time, or our credential swapped
  for another client's. Either way every removal would answer "not found",
  which normally means "already gone". So the first start records which tenant
  the credential names, every call compares it, and any sign that the control
  API is not what we left **pauses** the service: nothing is sent until an
  operator has looked (`SixnetAccounts.Release`). It never repairs anything by
  itself.
  """

  use Ecto.Schema

  import Ecto.Query

  alias SixnetAccounts.Alarm
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Repo

  require Logger

  @primary_key {:id, :integer, autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]

  schema "control_state" do
    field :tenant_id, Ecto.UUID
    field :cursor, :integer, default: 0
    field :anchor, :map
    field :paused_at, :utc_datetime_usec
    field :paused_reason, :string
    field :consumer_token, Ecto.UUID
    field :consumer_expires_at, :utc_datetime_usec

    timestamps()
  end

  @type t :: %__MODULE__{}
  @type refusal :: {:error, {:paused, reason :: String.t()}}

  @doc "The one row, made if it is not there."
  @spec get() :: t()
  def get do
    with nil <- Repo.get(__MODULE__, 1) do
      Repo.insert!(%__MODULE__{id: 1}, on_conflict: :nothing)
      Repo.get!(__MODULE__, 1)
    end
  end

  @spec paused?() :: boolean()
  def paused?, do: get().paused_at != nil

  @doc """
  Whether a call may be made. Not while paused, and not with a credential that
  names another tenant than the one this service began with, which pauses it.
  """
  @spec admit() :: :ok | refusal()
  def admit do
    case get() do
      %{paused_at: nil} ->
        with {:error, reason} <- check_tenant() do
          pause(reason)
          {:error, {:paused, reason}}
        end

      %{paused_reason: reason} ->
        {:error, {:paused, reason}}
    end
  end

  @doc """
  Compares the tenant our credential names with the one recorded, and records
  it if none is. Changes nothing else.
  """
  @spec check_tenant() :: :ok | {:error, String.t()}
  def check_tenant do
    case Client.tenant_id() do
      {:ok, tenant_id} ->
        if recorded_tenant(tenant_id) == tenant_id,
          do: :ok,
          else: {:error, "the credential names another tenant"}

      :error ->
        {:error, "the credential is missing or malformed"}
    end
  end

  defp recorded_tenant(ours) do
    with %{tenant_id: nil} <- get() do
      # Two instances starting at once: the first one's is kept.
      Repo.update_all(from(s in __MODULE__, where: is_nil(s.tenant_id)), set: [tenant_id: ours])
      get().tenant_id
    else
      %{tenant_id: recorded} -> recorded
    end
  end

  # What a pause for an answer that was not the control API's begins with,
  # wherever it was made (`SixnetAccounts.Control.Verdict` and the events
  # reader). A command's pause goes on to name the command.
  @unrecognised "an answer was not recognised"

  @doc """
  Whether the service is paused because an answer was not recognised.

  The other pauses are about a control API that is not as we left it: a
  database put back, a credential refused. This one is about what answers at
  its address not being the control API at all, and so nothing of anyone's is
  sent there, not even what a pause otherwise lets through: a node's own
  credential (`SixnetAccounts.Control.Client.withdraw_node/2`).
  """
  @spec unrecognised?() :: boolean()
  def unrecognised? do
    case get() do
      %{paused_at: %DateTime{}, paused_reason: @unrecognised <> _rest} -> true
      _other -> false
    end
  end

  @doc "Stops everything that is sent. One that is paused keeps its first reason."
  @spec pause(String.t()) :: :ok
  def pause(reason) when is_binary(reason) do
    _exists = get()
    now = DateTime.utc_now()

    {changed, _rows} =
      Repo.update_all(from(s in __MODULE__, where: is_nil(s.paused_at)),
        set: [paused_at: now, paused_reason: reason, updated_at: now]
      )

    if changed == 1, do: Alarm.sound(:control_paused, reason: reason)
    :ok
  end

  @doc false
  # In the supervision tree, after the database and before anything that
  # calls. A database that is not answering yet is no reason to fail to start:
  # every call makes the same comparison.
  def check_at_start do
    if Application.fetch_env!(:sixnet_accounts, SixnetAccounts.Control)[:check_at_start] do
      try do
        admit()
      rescue
        error in [DBConnection.ConnectionError, Postgrex.Error] ->
          Logger.error("the tenant was not checked at start: #{Exception.message(error)}")
      end
    end

    :ignore
  end
end
