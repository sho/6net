defmodule Sixnet.Overlay.EnrollmentMaterialTest do
  @moduledoc """
  The one table in this slice that is not a projection: the runtime token and
  the node credential an exchange handed out, encrypted, for one hour
  (design §9).

  Two claims are worth a test of their own, because both of them are about
  something NOT being somewhere. The secrets are not in a column anything can
  select in isolation, and they are not in an `inspect/1` of anything that
  holds them. The third is the clock: the TTL belongs to the secret and is
  enforced on every read, not to the sweeper's schedule — a row the sweep has
  not reached yet is already refused.
  """

  use Sixnet.DataCase, async: true

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.EnrollmentMaterial

  setup do
    scope = overlay_scope_fixture()

    %{scope: scope, enrollment: enrollment_fixture(scope, %{state: :registered})}
  end

  defp material,
    do: %{"node_credential" => "nc-secret-value", "runtime_token" => "rt-secret-value"}

  describe "store_material/3" do
    test "round-trips through Cloak and is unreadable in the raw column", ctx do
      assert {:ok, %DateTime{}} = Overlay.store_enrollment_material(ctx.enrollment, material())
      assert {:ok, read_back} = Overlay.fetch_enrollment_material(ctx.enrollment)
      assert read_back == material()

      [ciphertext] = Repo.all(from(row in "enrollment_material", select: row.ciphertext))
      refute ciphertext =~ "nc-secret-value"
      refute ciphertext =~ "rt-secret-value"
    end

    test "the row it wrote cannot be inspected into a log line", ctx do
      {:ok, _expires_at} = Overlay.store_enrollment_material(ctx.enrollment, material())

      row = Repo.one!(EnrollmentMaterial)

      refute inspect(row) =~ "nc-secret-value"
      refute inspect(row) =~ "rt-secret-value"
      refute inspect(%{material: row}) =~ "nc-secret-value"
    end

    test "the answer is the expiry and never the row", ctx do
      # A caller holding an `EnrollmentMaterial` struct is a caller holding
      # plaintext it did not ask for, one `inspect/1` of an enclosing tuple
      # away from a log line. The material left in the argument; it does not
      # come back.
      assert {:ok, expires_at} = Overlay.store_enrollment_material(ctx.enrollment, material())

      assert_in_delta DateTime.diff(expires_at, DateTime.utc_now()), 3600, 5
    end

    test "an enrollment holds one lot of material, and only the first", ctx do
      {:ok, _expires_at} = Overlay.store_enrollment_material(ctx.enrollment, material())

      assert {:error, %Ecto.Changeset{} = changeset} =
               Overlay.store_enrollment_material(ctx.enrollment, %{"node_credential" => "second"})

      assert errors_on(changeset).enrollment_id != []

      # A retried exchange must read back what it was already handed rather
      # than mint a second credential nobody can revoke.
      assert {:ok, %{"node_credential" => "nc-secret-value"}} =
               Overlay.fetch_enrollment_material(ctx.enrollment)
    end
  end

  describe "fetch_material/2" do
    test "an enrollment that never exchanged has nothing", ctx do
      assert {:error, :not_found} = Overlay.fetch_enrollment_material(ctx.enrollment)
    end

    test "past the hour it is refused, whatever the sweep has got round to", ctx do
      an_hour_ago = DateTime.add(DateTime.utc_now(), -3601, :second)

      {:ok, _expires_at} =
        Overlay.store_enrollment_material(ctx.enrollment, material(), an_hour_ago)

      # The row is still there — the sweep runs once a minute — and it is
      # already refused. The TTL is the secret's clock, not the schedule's.
      assert Repo.aggregate(EnrollmentMaterial, :count) == 1
      assert {:error, :expired} = Overlay.fetch_enrollment_material(ctx.enrollment)
    end

    test "the sweeper takes it away for good", ctx do
      an_hour_ago = DateTime.add(DateTime.utc_now(), -3601, :second)

      {:ok, _expires_at} =
        Overlay.store_enrollment_material(ctx.enrollment, material(), an_hour_ago)

      assert {1, nil} = Overlay.sweep_enrollment_material(DateTime.utc_now())
      assert {:error, :not_found} = Overlay.fetch_enrollment_material(ctx.enrollment)
    end
  end
end
