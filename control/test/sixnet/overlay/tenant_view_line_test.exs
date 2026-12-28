defmodule Sixnet.Overlay.TenantViewLineTest do
  @moduledoc """
  Where the numbers a tenant read as stored end, told from the claims alone
  (`Sixnet.Overlay.TenantView.cutter/2`).
  """

  use Sixnet.DataCase, async: true

  alias Sixnet.Overlay.TenantView

  @at ~U[2026-12-01 00:00:00.000000Z]

  # A claim that counted this many Worlds and configs stored.
  defp made(world, config \\ 0), do: %{at: @at, world: world, config: config}

  defp alone?(tenant, claims, document, number),
    do: TenantView.cutter(tenant, claims).alone?.(document, %{revision: number, at: @at})

  setup do
    %{tenants: for(_ <- 1..3, do: Ecto.UUID.generate())}
  end

  test "the line is the smallest numbers the claims that are not the tenant's own recorded", %{
    tenants: [one, two, three]
  } do
    # A second claim of the first tenant's own, before any other's, is no line.
    claims = [{one, made(0)}, {one, made(3, 1)}, {two, made(5, 2)}, {three, made(9, 9)}]

    assert alone?(one, claims, :world, 5)
    refute alone?(one, claims, :world, 6)
    assert alone?(one, claims, :config, 2)
    refute alone?(one, claims, :config, 3)

    # A claim with no tenant is another's.
    assert alone?(one, [{one, made(0)}, {nil, made(1)}], :world, 1)
    refute alone?(one, [{one, made(0)}, {nil, made(1)}], :world, 2)
  end

  test "the line is the same whichever of the others' claims comes first", %{
    tenants: [one, two, three]
  } do
    # The third's claim is dated before the second's, which counted less.
    for claims <- [
          [{one, made(0)}, {three, made(9, 2)}, {two, made(4, 1)}],
          [{one, made(0)}, {two, made(4, 1)}, {three, made(9, 2)}]
        ] do
      assert alone?(one, claims, :world, 4)
      refute alone?(one, claims, :world, 5)
      assert alone?(one, claims, :config, 1)
      refute alone?(one, claims, :config, 2)
    end
  end

  test "the line of each document is the smallest of its own numbers", %{
    tenants: [one, two, three]
  } do
    claims = [{one, made(0)}, {two, made(4, 7)}, {three, made(9, 2)}]

    assert alone?(one, claims, :world, 4)
    refute alone?(one, claims, :world, 5)
    assert alone?(one, claims, :config, 2)
    refute alone?(one, claims, :config, 3)
  end

  test "a claim that recorded nothing is read by its date, and the others by their numbers", %{
    tenants: [one, two, three]
  } do
    unrecorded = %{at: @at, world: nil, config: nil}
    before = DateTime.add(@at, -1, :microsecond)
    claims = [{one, unrecorded}, {two, unrecorded}, {three, made(9, 2)}]
    alone? = &TenantView.cutter(one, claims).alone?.(:world, %{revision: &1, at: &2})

    assert alone?.(5, before)
    # The instant of the claim is after it.
    refute alone?.(5, @at)
    # Before the one by its date, and not among what the other counted.
    refute alone?.(10, before)
  end

  test "a tenant that did not enrol the device has nothing by its stored number", %{
    tenants: [one, two, _three]
  } do
    claims = [{one, made(0)}, {two, made(5, 2)}]

    refute alone?(two, claims, :world, 1)
    refute alone?(two, claims, :config, 1)
    refute alone?(two, [], :world, 1)
  end

  test "a device no other has claimed is its tenant's alone, whatever is stored", %{
    tenants: [one, _two, _three]
  } do
    assert alone?(one, [{one, made(0)}], :world, 1_000)
    assert alone?(one, [{one, made(0)}, {one, made(4)}], :config, 1_000)
  end
end
