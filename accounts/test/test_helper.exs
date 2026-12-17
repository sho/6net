# `contract` tests call a real control API: see test/contract. The `e2e` test
# runs against a control plane of its own: see test/e2e/run.
ExUnit.start(exclude: [:contract, :e2e])
Ecto.Adapters.SQL.Sandbox.mode(SixnetAccounts.Repo, :manual)
