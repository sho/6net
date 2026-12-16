defmodule SixnetAccounts.Alarm do
  @moduledoc """
  Tells an operator that something needs them.

  An alarm is an error in the log that begins `ALARM`, with its name, and a
  `[:sixnet_accounts, :alarm]` telemetry event. It never holds a personal fact
  or a secret: ids and counts only.
  """

  require Logger

  @spec sound(atom(), keyword()) :: :ok
  def sound(name, details \\ []) when is_atom(name) do
    :telemetry.execute([:sixnet_accounts, :alarm], %{count: 1}, %{
      name: name,
      details: Map.new(details)
    })

    Logger.error("ALARM #{name} #{inspect(details)}")
  end
end
