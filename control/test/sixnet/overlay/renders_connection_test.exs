defmodule Sixnet.Overlay.RendersConnectionTest do
  @moduledoc """
  What the reconciler's comparison leaves of itself on the connection it ran on.

  It turns the database's compiling (`jit`) off for its own transaction. A
  sandboxed test is one transaction from end to end, so there the setting is
  still off after the call however it was made. Here the call has a real
  transaction, on a connection that goes back to the pool.
  """

  use ExUnit.Case, async: true

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Renders
  alias Sixnet.Repo

  test "the comparison leaves `jit` as it found it on the connection" do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!("SET jit = on")

      try do
        Renders.stale_node_ids(slack_seconds: 0)
        assert %Postgrex.Result{rows: [["on"]]} = Repo.query!("SHOW jit")
      after
        Repo.query!("RESET jit")
      end
    end)
  end
end
