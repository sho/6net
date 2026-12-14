ExUnit.start()

# The platform network is one fixed row. It is committed here, once, so that
# tests read it rather than each inserting it and queueing behind the others.
Sixnet.Repo.insert!(
  %Sixnet.Overlay.Network{id: Sixnet.Overlay.Network.platform_id(), name: "6net", slug: "sixnet"},
  on_conflict: :nothing
)

Ecto.Adapters.SQL.Sandbox.mode(Sixnet.Repo, :manual)
