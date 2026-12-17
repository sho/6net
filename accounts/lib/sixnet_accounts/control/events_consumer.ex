defmodule SixnetAccounts.Control.EventsConsumer do
  @moduledoc """
  The process that reads the control API's events, one page after another
  (`SixnetAccounts.Control.Events`).

  A poll waits up to 30 seconds for news, so it goes straight on after a page.
  It waits a little after the control API did not answer, and longer while the
  service is paused or another instance is reading.
  """

  use GenServer

  require Logger

  alias SixnetAccounts.Control.Events

  @again_ms %{ok: 0, unknown: 5_000, busy: 30_000, paused: 30_000}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    if Application.fetch_env!(:sixnet_accounts, SixnetAccounts.Control)[:events_consumer] do
      send(self(), :poll)
      {:ok, %{token: Ecto.UUID.generate()}}
    else
      :ignore
    end
  end

  @impl GenServer
  def handle_info(:poll, state) do
    result =
      try do
        Events.poll(token: state.token)
      rescue
        error in [DBConnection.ConnectionError, Postgrex.Error] ->
          Logger.error("the events were not read: #{Exception.message(error)}")
          :unknown
      end

    Process.send_after(self(), :poll, Map.fetch!(@again_ms, result))
    {:noreply, state}
  end
end
