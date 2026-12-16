# `contract` tests call a real control API: see test/contract.
ExUnit.start(exclude: [:contract])
Ecto.Adapters.SQL.Sandbox.mode(SixnetAccounts.Repo, :manual)
