defmodule Sixnet.Unboxed do
  @moduledoc """
  Deletes the rows an unboxed test commits that its own cleanup does not.

  A sandboxed test's writes roll back with its transaction. An unboxed one
  commits, and a test that deletes the organizations it made still leaves
  rows behind that outlive them:

    * Oban jobs. `config :sixnet, Oban, testing: :manual` means nothing
      ever drains the queue, and enrolling a node or granting it an address
      each queue a `Sixnet.Overlay.RenderWorker` render.
    * Users. A fixture's user outlives the organizations it belonged to.
    * `overlay_prefixes` slots. A slot is spent once it has been handed out
      and the FK nilifies when its organization goes (`Sixnet.Overlay.Prefix`).
    * `derp_revocations` rows. A node's closed keys get one each, and the
      table names its node with no foreign key, so deleting the node leaves
      them (`Sixnet.Overlay.DerpRevocation`).
    * The system organization, which the overlay fixtures create when it is
      missing (`Sixnet.AccountsFixtures.system_org_fixture/0`).

  Left behind, these pile up run after run in a local test database and break
  tests that never wrote them. `Sixnet.CommittedRows` fails a run that
  leaves any.

  `discard_commits_on_exit/0` records each table's high-water mark and, on
  exit, deletes every row above it. Every such row belongs to this test: an
  unboxed test is `async: false`, so nothing else is committing while it runs,
  and the sandboxed tests beside it roll theirs back. Users are marked by
  `inserted_at` rather than id: their ids are random UUIDs, and their
  timestamps are whole seconds, so the mark is the second the test started.
  Rows below the mark are someone else's and are left alone.

  Call it FIRST in `setup`, before the committed writes it is there to catch.
  `on_exit` callbacks run in reverse order, so registering it first also means
  it runs last: after the test's own cleanup has deleted the organizations
  and nodes that reference these rows.
  """

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.DerpRevocation
  alias Sixnet.Overlay.Prefix.Slot
  alias Sixnet.Repo

  @spec discard_commits_on_exit() :: :ok
  def discard_commits_on_exit do
    started = DateTime.truncate(DateTime.utc_now(), :second)

    marks =
      unboxed(fn ->
        %{
          system_org?: Repo.exists?(from(o in Network, where: o.id == ^Network.platform_id())),
          slot: Repo.aggregate(Slot, :max, :index),
          job: Repo.aggregate(Oban.Job, :max, :id),
          derp_revocation: Repo.aggregate(DerpRevocation, :max, :seq)
        }
      end)

    ExUnit.Callbacks.on_exit(fn ->
      unboxed(fn ->
        if not marks.system_org? do
          Repo.delete_all(from(o in Network, where: o.id == ^Network.platform_id()))
        end

        Repo.delete_all(from(u in Subject, where: u.kind == "user" and u.inserted_at >= ^started))
        Repo.delete_all(above(Slot, :index, marks.slot))
        Repo.delete_all(above(Oban.Job, :id, marks.job))
        Repo.delete_all(above(DerpRevocation, :seq, marks.derp_revocation))
      end)
    end)
  end

  defp above(queryable, _field, nil), do: queryable
  defp above(queryable, field, mark), do: where(queryable, [row], field(row, ^field) > ^mark)

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
