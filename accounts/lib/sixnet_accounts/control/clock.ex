defmodule SixnetAccounts.Control.Clock do
  @moduledoc """
  The database's clock, for leases: every worker shares it.

  Our columns hold UTC without a zone, so the zone is taken off here. Without
  that, Postgres would compare the two by the connection's own zone.
  """

  defmacro db_now do
    quote do: fragment("(clock_timestamp() AT TIME ZONE 'UTC')")
  end

  defmacro db_in(seconds) do
    quote do
      fragment(
        "(clock_timestamp() AT TIME ZONE 'UTC') + make_interval(secs => ?)",
        unquote(seconds)
      )
    end
  end
end
