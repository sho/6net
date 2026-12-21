defmodule SixnetWeb.Api.ComputerPlacementTest do
  @moduledoc """
  A computer placed on its runner after it was made, over the control API.

  A client puts a computer twice: when it is registered, before any runner has
  it (`runner: null`), and again when it is placed (`runner: "sgp"`). The
  second put is an update of the first, and must place it: a computer that is
  never placed is refused by the computer listener as `not_a_computer`.

  The runner moves when a put names one, and stays when a put names none: a
  client ends a computer by removing it, never by unplacing it, so a put
  without a runner is a relabel, or the registration's put sent again.
  """

  # Not async: it configures the runners, which are the application's env.
  use SixnetWeb.ConnCase, async: false

  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  setup do
    previous = Application.get_env(:sixnet, ComputerRunners)
    on_exit(fn -> Application.put_env(:sixnet, ComputerRunners, previous) end)

    Application.put_env(:sixnet, ComputerRunners,
      runners:
        Jason.encode!([
          %{id: "sgp", node_id: "00000000-0000-7000-8000-000000000002"},
          %{id: "fra", node_id: "00000000-0000-7000-8000-000000000003"}
        ]),
      retired: ""
    )

    platform!()
    credential = credential!()
    network = network!(credential)
    computer = UUIDv7.generate()
    base = "/networks/#{network}"

    %{
      credential: credential,
      network: network,
      base: base,
      computer: computer,
      path: "#{base}/subjects/#{computer}"
    }
  end

  # The puts a client sends for a computer it registered and then placed.
  defp registered(label \\ "computer"),
    do: %{kind: "computer", label: label, runner: nil, purpose: "site_runtime"}

  defp placed(runner, label \\ "computer"),
    do: %{kind: "computer", label: label, runner: runner, purpose: "site_runtime"}

  defp put!(ctx, status, body), do: call!(ctx.credential, :put, ctx.path, status, body)

  defp stored(ctx), do: Repo.get!(Subject, ctx.computer)

  describe "PUT a computer again" do
    test "places it on the runner the second put names", ctx do
      assert %{"runner" => nil, "purpose" => "site_runtime"} = put!(ctx, 200, registered())
      assert %Subject{runner: nil} = stored(ctx)

      assert %{"runner" => "sgp", "purpose" => "site_runtime"} = put!(ctx, 200, placed("sgp"))
      assert %Subject{runner: "sgp", purpose: "site_runtime"} = stored(ctx)
    end

    test "moves it to another runner", ctx do
      put!(ctx, 200, placed("sgp"))
      assert %{"runner" => "fra"} = put!(ctx, 200, placed("fra"))
      assert %Subject{runner: "fra"} = stored(ctx)
    end

    test "that names no runner leaves the one it has, and changes its label", ctx do
      put!(ctx, 200, registered())
      put!(ctx, 200, placed("sgp"))

      # The registration's put sent again, late or repeated.
      assert %{"runner" => "sgp"} = put!(ctx, 200, registered())

      # A relabel that does not carry the field at all.
      assert %{"runner" => "sgp", "label" => "renamed", "purpose" => "site_runtime"} =
               put!(ctx, 200, %{kind: "computer", label: "renamed"})

      assert %Subject{runner: "sgp", label: "renamed", purpose: "site_runtime"} = stored(ctx)
    end

    test "that names another purpose is refused and does not place it", ctx do
      plain = %{kind: "computer", label: "plain", runner: nil}
      assert %{"purpose" => nil, "runner" => nil} = put!(ctx, 200, plain)

      assert put!(ctx, 409, placed("sgp", "changed")) == %{"error" => "purpose_fixed"}
      assert %Subject{runner: nil, label: "plain", purpose: nil} = stored(ctx)

      # Without the purpose it places, as it always would have.
      assert %{"runner" => "sgp", "purpose" => nil} =
               put!(ctx, 200, %{plain | runner: "sgp"})
    end

    test "of another tenant, kind or network is not found and leaves its runner", ctx do
      put!(ctx, 200, placed("sgp"))

      other = credential!()
      elsewhere = network!(other)
      path = "/networks/#{elsewhere}/subjects/#{ctx.computer}"
      assert call!(other, :put, path, 404, placed("fra")) == %{"error" => "not_found"}

      second = network!(ctx.credential)
      path = "/networks/#{second}/subjects/#{ctx.computer}"
      assert call!(ctx.credential, :put, path, 404, placed("fra")) == %{"error" => "not_found"}

      assert put!(ctx, 404, %{kind: "runtime", label: "box"}) == %{"error" => "not_found"}

      assert %Subject{runner: "sgp", label: "computer", organization_id: network} = stored(ctx)
      assert network == ctx.network
    end
  end

  test "a runner is refused on anything but a computer", ctx do
    for kind <- ["machine", "runtime"] do
      path = "#{ctx.base}/subjects/#{UUIDv7.generate()}"
      body = %{kind: kind, label: "box", runner: "sgp"}

      assert %{"error" => "invalid", "fields" => %{"runner" => _}} =
               call!(ctx.credential, :put, path, 422, body)
    end

    machine = machine!(ctx.credential, ctx.network)
    path = "#{ctx.base}/subjects/#{machine}"
    body = %{kind: "machine", label: "box", runner: "sgp"}

    assert %{"error" => "invalid"} = call!(ctx.credential, :put, path, 422, body)
    assert %Subject{runner: nil} = Repo.get!(Subject, machine)
  end

  describe "the computer listener" do
    setup ctx do
      put!(ctx, 200, registered())
      machine = UUIDv7.generate()
      made = %{kind: "machine", label: "computer", computer_id: ctx.computer}
      call!(ctx.credential, :put, "#{ctx.base}/subjects/#{machine}", 200, made)

      enrollments = "#{ctx.base}/computers/#{ctx.computer}/enrollments"

      %{"enrollment" => material} =
        call!(ctx.credential, :post, enrollments, 201, %{machine_id: machine})

      %{material: material}
    end

    defp register(%{"preauth_key" => "hskey-auth-" <> ordinal}) do
      secret = Application.get_env(:sixnet, Sixnet.Overlay)[:head_shared_secret]

      body = %{
        preauth_key_id: "pak-" <> ordinal,
        node_key: "nodekey:#{ordinal}",
        machine_key: "mkey:#{ordinal}",
        head_node_id: "hn-#{ordinal}",
        computer_listener: true
      }

      build_conn()
      |> put_req_header("authorization", "Bearer " <> secret)
      |> put_req_header("content-type", "application/json")
      |> post("/overlay/head/register", Jason.encode!(body))
    end

    test "refuses a computer not yet placed, and takes it once it is", ctx do
      enrollment_id = ctx.material["enrollment_id"]

      assert ctx.material |> register() |> json_response(409) == %{"error" => "not_a_computer"}
      assert %Enrollment{state: :issued, node_id: nil} = Repo.get!(Enrollment, enrollment_id)

      put!(ctx, 200, placed("sgp"))

      assert %{"node_id" => node_id} = ctx.material |> register() |> json_response(200)

      assert %Enrollment{state: :registered, node_id: ^node_id} =
               Repo.get!(Enrollment, enrollment_id)

      # The registration's put, sent again, does not take it back off.
      put!(ctx, 200, registered())
      assert %{"node_id" => ^node_id} = ctx.material |> register() |> json_response(200)
    end
  end
end
