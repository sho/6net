defmodule Sixnet.Overlay.KindsTest do
  @moduledoc """
  The table of kinds against the lists it replaced.

  Before `Sixnet.Overlay.Kinds`, what a kind was stood in a dozen lists of
  names and function clauses, each in the module that asked. They are copied
  here as they were written, each with where it stood, and every question the
  table answers is asked of every kind both ways: of the old lists, and of the
  table. `Sixnet.Overlay.KindsBehaviourTest` asks the same of the running
  system.
  """

  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OwnerReach
  alias Sixnet.Overlay.Services

  # ── The lists as they stood, each with its file and line at 5005fd6 ───────

  # overlay/node_service.ex:79, the column's `Ecto.Enum`. The words the API
  # took were these as strings (api/policy.ex:23), and the reducer had a clause
  # for each (overlay/node_service_reducer.ex:90-98).
  @all [:db, :preview, :egress, :api, :gateway, :ssh, :desk, :vmrunner, :site_runtime]
  # overlay/services.ex:82, :98 and :104: what each owner may declare.
  @case_runtime_kinds [:preview, :api]
  @machine_kinds [:db, :egress, :api, :gateway, :ssh, :desk, :vmrunner]
  @user_kinds [:api, :ssh, :desk]
  # overlay/services.ex:838-842, the words a heartbeat's kind was looked up
  # by owner for, and what each owner's heartbeat might then claim: :853, :864
  # and :111.
  @heartbeat_words [:db, :preview, :egress, :api, :gateway]
  @case_runtime_self_declarable @case_runtime_kinds
  @machine_self_declarable @machine_kinds -- [:gateway, :ssh, :desk, :vmrunner]
  @user_self_declarable [:api]
  # overlay/services.ex:123.
  @server_kinds [:gateway, :vmrunner, :site_runtime]
  # overlay/reach_grants.ex:62.
  @gateway_only_kinds [:site_runtime, :vmrunner]
  # overlay/owner_reach.ex:63.
  @owner_only_kinds [:ssh, :desk]
  # overlay/render.ex:843.
  @forwardable_kinds [:vmrunner, :site_runtime]
  # api/policy.ex:25 and overlay/inspection.ex:396.
  @forwarding_kinds [:db, :preview]
  # overlay/services.ex:97.
  @site_runtime_port 7471

  # Each question as the code before asked it, with the place that asked.
  defp before(kind) do
    %{
      # api/policy.ex:609
      "the API's word for it" => {:ok, kind},
      # overlay/node_service_reducer.ex:90-98
      "the reducer's kind for its word" => kind,
      # overlay/services.ex:1178
      "a case runtime may declare it" => kind in @case_runtime_kinds,
      # overlay/services.ex:1181 and :509
      "a machine may declare it" => kind in @machine_kinds,
      # overlay/services.ex:1184, overlay/owner_reach.ex:72 (the kinds a
      # person's other devices reach), overlay.ex:999, overlay/refusals.ex:385
      "a person may declare it" => kind in @user_kinds,
      # overlay/services.ex:838-865
      "a case runtime's heartbeat may claim it" =>
        kind in @heartbeat_words and kind in @case_runtime_self_declarable,
      "a machine's heartbeat may claim it" =>
        kind in @heartbeat_words and kind in @machine_self_declarable,
      "a person's device's heartbeat may claim it" =>
        kind in @heartbeat_words and kind in @user_self_declarable,
      # overlay.ex:749
      "no client declares it" => kind in @server_kinds,
      # overlay/services.ex:439
      "withdrawn, it may be entered again as another kind" => kind not in @server_kinds,
      # overlay/grants.ex:529
      "the gateway is given a path to it" => kind not in @owner_only_kinds,
      # overlay.ex:1317
      "an Allow from the gateway is refused" => kind in @owner_only_kinds,
      # overlay/reach_grants.ex:608 and :599
      "another node may be granted a path to it" => kind not in @gateway_only_kinds,
      # overlay/policy/compiler.ex:194
      "policy leaves its port closed" => kind in @gateway_only_kinds,
      # overlay/reach_grants.ex:591 and overlay/render.ex:876
      "a path to it is its own gateway's alone" => kind in @gateway_only_kinds,
      # overlay/render.ex:843
      "its node's document marks it forwardable" => kind in @forwardable_kinds,
      # api/policy.ex:625 and overlay/inspection.ex:396
      "it may name a destination" => kind in @forwarding_kinds,
      # overlay/services.ex:97
      "its one port" => if(kind == :site_runtime, do: @site_runtime_port)
    }
  end

  # The same questions, asked of the table as the code asks them now.
  defp now(kind) do
    %{
      "the API's word for it" => Kinds.fetch(Atom.to_string(kind)),
      "the reducer's kind for its word" => Kinds.from_word(Atom.to_string(kind)),
      "a case runtime may declare it" => kind in Kinds.declared_by(:runtime),
      "a machine may declare it" => kind in Kinds.declared_by(:machine),
      "a person may declare it" => kind in Kinds.declared_by(:user),
      "a case runtime's heartbeat may claim it" => kind in Kinds.heartbeat(:runtime),
      "a machine's heartbeat may claim it" => kind in Kinds.heartbeat(:machine),
      "a person's device's heartbeat may claim it" => kind in Kinds.heartbeat(:user),
      "no client declares it" => kind in Kinds.server_placed(),
      "withdrawn, it may be entered again as another kind" => Kinds.rekindable?(kind),
      "the gateway is given a path to it" => kind in Kinds.for_gateway(),
      "an Allow from the gateway is refused" => not Kinds.for_gateway?(%{kind: kind}),
      "another node may be granted a path to it" => Kinds.for_others?(%{kind: kind}),
      "policy leaves its port closed" => not Kinds.for_others?(%{kind: kind}),
      "a path to it is its own gateway's alone" => Kinds.reach(%{kind: kind}) == :gateway,
      "its node's document marks it forwardable" => Kinds.forwardable?(%{kind: kind}),
      "it may name a destination" => Kinds.forwards?(kind),
      "its one port" => Kinds.port(kind)
    }
  end

  for kind <- @all do
    test "#{kind} answers every question as the lists did" do
      assert now(unquote(kind)) == before(unquote(kind))
    end
  end

  test "the kinds are the nine, and each list a caller still reads is as it was" do
    assert Kinds.names() == @all
    assert NodeService.kinds() == @all
    assert Kinds.declared_by(:runtime) == @case_runtime_kinds
    assert Kinds.declared_by(:machine) == @machine_kinds
    assert Kinds.declared_by(:user) == @user_kinds
    assert Services.user_kinds() == @user_kinds
    assert OwnerReach.kinds() == @user_kinds
    assert Services.server_kinds() == @server_kinds
    assert Kinds.for_gateway() == @all -- @owner_only_kinds

    assert Enum.sort(for(kind <- @all, Kinds.reach(kind) == :gateway, do: kind)) ==
             Enum.sort(@gateway_only_kinds)
  end

  test "a row answers each of its questions with a word the table defines" do
    for {kind, row} <- Kinds.table() do
      assert Enum.sort(Map.keys(row)) == [
               :carry,
               :forwards,
               :heartbeat,
               :owners,
               :placed_by,
               :port,
               :reach
             ],
             "#{kind} has another set of answers"

      assert row.reach in [:open, :owner, :gateway]
      assert row.carry in [:none, :socket]
      assert row.placed_by in [:client, :server]
      assert is_boolean(row.forwards)
      assert row.owners -- Kinds.owners() == []
      # A heartbeat claims only what its node's owner may declare.
      assert row.heartbeat -- row.owners == []
    end
  end

  describe "a word with no row" do
    test "is no kind the API or a heartbeat takes" do
      for word <- ["printer", "", "DB", "db ", "Elixir.Sixnet", nil, :db, 7] do
        assert Kinds.fetch(word) == :error
      end
    end

    test "gets the closed answer to every question" do
      # `:printer` stands for an atom that is no kind: nothing loads one, and
      # it is answered as closed all the same.
      for kind <- ["printer", "", :printer, nil] do
        assert Kinds.reach(kind) == :closed
        assert Kinds.reach(%{kind: kind}) == :closed
        refute Kinds.for_gateway?(kind)
        refute Kinds.for_others?(kind)
        refute Kinds.forwardable?(kind)
        refute Kinds.forwardable?(%{kind: kind})
        refute Kinds.forwards?(kind)
        refute Kinds.rekindable?(kind)
        refute Kinds.known?(kind)

        for owner <- Kinds.owners() do
          refute kind in Kinds.declared_by(owner)
          refute kind in Kinds.heartbeat(owner)
        end
      end
    end

    test "is kept as the word it is, and a known word is its atom" do
      assert Kinds.from_word("printer") == "printer"
      assert Kinds.to_word("printer") == "printer"

      for kind <- @all do
        assert Kinds.from_word(Atom.to_string(kind)) == kind
        assert Kinds.to_word(kind) == Atom.to_string(kind)
      end
    end
  end

  describe "a service of a word with no row, by the answers it carries" do
    defp carrying(reach, carry, kind \\ "printer"), do: %{kind: kind, reach: reach, carry: carry}

    test "is reached as its reach says, and by nobody when that is no word known here" do
      for {word, reach, gateway?, others?} <- [
            {"open", :open, true, true},
            {"owner", :owner, false, true},
            {"gateway", :gateway, true, false},
            {"closed", :closed, false, false},
            {"team", :closed, false, false},
            {"OPEN", :closed, false, false},
            {"", :closed, false, false},
            {nil, :closed, false, false},
            {:open, :closed, false, false},
            {7, :closed, false, false}
          ],
          carry <- ["none", "socket", nil] do
        service = carrying(word, carry)
        assert Kinds.reach(service) == reach
        assert Kinds.for_gateway?(service) == gateway?
        assert Kinds.for_others?(service) == others?
        # Withdrawn, it may be entered again as another kind only where it
        # says who reaches it: that is a kind its tenant put there.
        assert Kinds.rekindable?(service) == (reach != :closed)
      end

      refute Kinds.rekindable?(%{kind: "printer"})
      refute Kinds.rekindable?("printer")
    end

    test "is carried only as a socket that is the gateway's alone" do
      for reach <- ["open", "owner", "gateway", "team", nil],
          carry <- ["socket", "none", "pipe", "SOCKET", "", nil, :socket] do
        assert Kinds.forwardable?(carrying(reach, carry)) ==
                 (reach == "gateway" and carry == "socket")
      end
    end

    test "is nothing a kind in the table reads: the table answers for those" do
      for kind <- Kinds.names(),
          reach <- ["open", "owner", "gateway", "team", nil],
          carry <- ["socket", "none", nil] do
        service = carrying(reach, carry, kind)
        assert Kinds.reach(service) == Kinds.reach(kind)
        assert Kinds.forwardable?(service) == Kinds.forwardable?(kind)
        assert Kinds.for_gateway?(service) == Kinds.for_gateway?(kind)
        assert Kinds.for_others?(service) == Kinds.for_others?(kind)
        assert Kinds.rekindable?(service) == Kinds.rekindable?(kind)
      end
    end

    test "a declaration leaves a kind in the table none, and any other the words it says" do
      said = %{"reach" => "open", "carry" => "socket"}

      for kind <- Kinds.names(), do: assert(Kinds.copied(kind, said) == {nil, nil})

      assert Kinds.copied("printer", said) == {"open", "socket"}
      assert Kinds.copied("printer", %{}) == {nil, nil}
      assert Kinds.copied("printer", %{"reach" => "team"}) == {"team", nil}
      assert Kinds.copied("printer", %{"reach" => 7, "carry" => ["socket"]}) == {nil, nil}
      assert Kinds.copied("printer", %{"reach" => :open, "carry" => %{}}) == {nil, nil}
    end
  end

  describe "the column" do
    test "holds a known kind as its atom and any other word as itself" do
      for kind <- @all, word = Atom.to_string(kind) do
        assert Kinds.Type.cast(kind) == {:ok, kind}
        assert Kinds.Type.cast(word) == {:ok, kind}
        assert Kinds.Type.dump(kind) == {:ok, word}
        assert Kinds.Type.load(word) == {:ok, kind}
      end

      assert Kinds.Type.cast("printer") == {:ok, "printer"}
      assert Kinds.Type.dump("printer") == {:ok, "printer"}
      assert Kinds.Type.load("printer") == {:ok, "printer"}
    end

    test "takes no atom that is not a kind, and nothing that is not a word" do
      for other <- [:printer, nil, "", 7, %{}] do
        assert Kinds.Type.cast(other) == :error
      end

      for other <- [:printer, nil, 7] do
        assert Kinds.Type.dump(other) == :error
      end

      assert Kinds.Type.load(nil) == :error
    end
  end
end
