defmodule SixnetAccounts do
  @moduledoc """
  6net's own accounts: the people who sign in to 6net itself, their
  organisations, and what those organisations ask of the control API.

  This is one client of the control API among others. It shares no code, no
  database and no secret with the service behind it, and reaches it only
  through `SixnetAccounts.Control.Client`.
  """
end
