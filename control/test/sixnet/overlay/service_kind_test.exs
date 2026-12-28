defmodule Sixnet.Overlay.ServiceKindTest do
  @moduledoc """
  A tenant's own kind as a row: what a definition may say, and that the
  database says the same of a row written past the changeset.
  """

  use Sixnet.DataCase, async: true

  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.ServiceKind
  alias Sixnet.Repo

  defp definition(attrs) do
    given = Map.merge(%{tenant_id: UUIDv7.generate(), name: "printer"}, Map.new(attrs))
    ServiceKind.changeset(%ServiceKind{}, Map.merge(%{reach: "gateway", carry: "none"}, given))
  end

  defp errors(changeset), do: for({field, {message, _}} <- changeset.errors, do: {field, message})

  # The row as SQL, so the database's own checks answer and not the changeset.
  defp insert_raw(attrs) do
    row =
      Map.merge(
        %{name: "printer", reach: "gateway", carry: "none", port: nil},
        Map.new(attrs)
      )

    Repo.query(
      """
      INSERT INTO service_kinds (id, tenant_id, name, reach, carry, port, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, now(), now())
      """,
      [
        Ecto.UUID.dump!(UUIDv7.generate()),
        Ecto.UUID.dump!(Map.get(row, :tenant_id, UUIDv7.generate())),
        row.name,
        row.reach,
        row.carry,
        row.port
      ]
    )
  end

  defp refused(result) do
    assert {:error, %Postgrex.Error{postgres: %{constraint: constraint}}} = result
    constraint
  end

  test "every pair of answers a definition may hold" do
    for {reach, carry, allowed?} <- [
          {"open", "none", true},
          {"owner", "none", true},
          {"gateway", "none", true},
          {"gateway", "socket", true},
          {"open", "socket", false},
          {"owner", "socket", false}
        ] do
      changeset = definition(reach: reach, carry: carry)
      assert changeset.valid? == allowed?, "#{reach}, #{carry}"
      unless allowed?, do: assert(errors(changeset) == [carry: "needs reach gateway"])

      # And the database, of the same row written past the changeset.
      result = insert_raw(reach: reach, carry: carry)

      if allowed?,
        do: assert({:ok, _} = result),
        else: assert(refused(result) == "service_kinds_socket_is_the_gateways")
    end
  end

  test "an answer that is no word of the table's is no definition" do
    assert errors(definition(reach: "team")) == [reach: "is invalid"]
    assert errors(definition(carry: "pipe")) == [carry: "is invalid"]
    assert errors(definition(reach: "closed")) == [reach: "is invalid"]
    assert refused(insert_raw(reach: "team")) == "service_kinds_reach"
    assert refused(insert_raw(carry: "pipe")) == "service_kinds_carry"
  end

  test "a name is lower-case letters, digits and _, from a letter, at most 32" do
    longest = "p" <> String.duplicate("a", 31)

    for name <- ["printer", "p", "label_printer_2", "a1", longest] do
      assert definition(name: name).valid?, name
      assert {:ok, _} = insert_raw(name: name)
    end

    for name <- [
          "",
          "Printer",
          "1printer",
          "_printer",
          "label-printer",
          "label printer",
          "printer\n",
          "printer.",
          "prïnter",
          longest <> "a"
        ] do
      refute definition(name: name).valid?, inspect(name)
      assert refused(insert_raw(name: name)) == "service_kinds_name_form"
    end
  end

  test "the nine are the control plane's, and no tenant defines one" do
    for kind <- Kinds.names() do
      name = Atom.to_string(kind)
      assert Regex.match?(ServiceKind.name_form(), name)
      assert errors(definition(name: name)) == [name: "is reserved"]
    end
  end

  test "a port is a port, or none" do
    assert definition(port: nil).valid?
    assert definition(port: 1).valid?
    assert definition(port: 65_535).valid?
    refute definition(port: 0).valid?
    refute definition(port: 65_536).valid?
    assert refused(insert_raw(port: 0)) == "service_kinds_port_range"
    assert refused(insert_raw(port: 65_536)) == "service_kinds_port_range"
  end

  test "a name is defined once in a tenant, and again in another" do
    tenant = UUIDv7.generate()
    assert {:ok, first} = Repo.insert(definition(tenant_id: tenant, reach: "open"))
    assert first.retired_at == nil

    assert {:error, taken} = Repo.insert(definition(tenant_id: tenant, reach: "gateway"))
    assert errors(taken) == [name: "has already been taken"]

    # Another tenant's word is its own, with its own answers.
    assert {:ok, other} = Repo.insert(definition(reach: "gateway", carry: "socket"))
    assert other.tenant_id != tenant
    assert {other.reach, other.carry} == {:gateway, :socket}
    assert Repo.get!(ServiceKind, first.id).reach == :open
  end

  test "the words a service of the kind carries are the ones the table reads" do
    for {reach, carry} <- [
          {:open, :none},
          {:owner, :none},
          {:gateway, :none},
          {:gateway, :socket}
        ] do
      carried = ServiceKind.answers(%ServiceKind{reach: reach, carry: carry})
      service = %{kind: "printer", reach: carried["reach"], carry: carried["carry"]}

      assert Kinds.copied("printer", carried) == {carried["reach"], carried["carry"]}
      assert Kinds.reach(service) == reach
      assert Kinds.forwardable?(service) == (carry == :socket)
    end
  end
end
