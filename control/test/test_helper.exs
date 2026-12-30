# A test tagged `:long` takes minutes and is left out of the default run. Each
# says in its own comment what it is for and how to run it.
ExUnit.start(exclude: [:long])

# The platform network is one fixed row. It is committed here, once, so that
# tests read it rather than each inserting it and queueing behind the others.
Sixnet.Repo.insert!(
  %Sixnet.Overlay.Network{id: Sixnet.Overlay.Network.platform_id(), name: "6net", slug: "sixnet"},
  on_conflict: :nothing
)

Ecto.Adapters.SQL.Sandbox.mode(Sixnet.Repo, :manual)

# A row that a test commits and does not delete fails the run, which names its
# table.
Sixnet.CommittedRows.guard_suite()
