defmodule Sixnet.Overlay.FirstClientTest do
  @moduledoc """
  Each rule of `Sixnet.Overlay.FirstClient`, asked of all nine kinds, and of
  the same three names as words that arrived as data. What the rules do to a
  request is in the tests of the doors they are asked at
  (`SixnetWeb.Api.DeskDoorTest`, `RunnerDoorTest`, `SiteRuntimeTest`,
  `Sixnet.Overlay.KindsBehaviourTest`).
  """

  use ExUnit.Case, async: true

  import Ecto.Query, only: [from: 2]

  alias Sixnet.Overlay.FirstClient
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.NodeService

  @install "0198a7f0-0000-7000-8000-000000000001"
  @other "0198a7f0-0000-7000-8000-000000000002"

  # The kinds a rule says yes to, of the nine.
  defp yes(rule), do: Enum.filter(Kinds.names(), rule)

  test "the three are kinds of the table, and no other is the first client's" do
    assert FirstClient.kinds() == [:desk, :vmrunner, :site_runtime]
    assert FirstClient.kinds() -- Kinds.names() == []
  end

  describe "a Desk core's door" do
    test "is a desk service, and nothing else" do
      assert yes(&FirstClient.door?(%NodeService{kind: &1})) == [:desk]
      refute FirstClient.door?(nil)
    end

    test "as a condition on a query, names the same kind" do
      query = from(service in NodeService, where: ^FirstClient.where_door())
      {sql, [param]} = Ecto.Adapters.SQL.to_sql(:all, Sixnet.Repo, query)

      assert sql =~ ~s("kind" = $1)
      assert param == "desk"
    end

    test "is the one word a declared event may name it by" do
      assert Enum.filter(Enum.map(Kinds.names(), &Atom.to_string/1), &FirstClient.door_word?/1) ==
               ["desk"]

      refute FirstClient.door_word?(:desk)
      refute FirstClient.door_word?(nil)
    end

    test "alone names an install, and takes the locks of a Desk's links" do
      assert yes(&FirstClient.names_install?/1) == [:desk]
      assert yes(&FirstClient.locks_install_links?/1) == [:desk]
    end

    test "is taken over by another install's declaration, and by nothing else" do
      held = %NodeService{kind: :desk, desk_machine_id: @install}

      assert FirstClient.taken_over?(held, %{kind: :desk, desk_machine_id: @other})
      refute FirstClient.taken_over?(held, %{kind: :desk, desk_machine_id: @install})
      refute FirstClient.taken_over?(held, %{kind: :desk, desk_machine_id: nil})
      refute FirstClient.taken_over?(held, %{kind: :desk})
      # A door that records no install is taken over by one that names itself.
      assert FirstClient.taken_over?(%NodeService{kind: :desk}, %{
               kind: :desk,
               desk_machine_id: @other
             })

      for kind <- Kinds.names() -- [:desk] do
        refute FirstClient.taken_over?(%NodeService{kind: kind, desk_machine_id: @install}, %{
                 kind: kind,
                 desk_machine_id: @other
               })

        refute FirstClient.taken_over?(held, %{kind: kind, desk_machine_id: @other})

        refute FirstClient.taken_over?(%NodeService{kind: kind, desk_machine_id: @install}, %{
                 kind: :desk,
                 desk_machine_id: @other
               })
      end
    end

    test "is approved for its owner when asked with the door's own word" do
      reason = "a desk door, approved for its owner"

      assert yes(&match?({:ok, ^reason}, FirstClient.approval_word(&1, "desk_door"))) == [:desk]

      for word <- [true, "true", "desk", nil] do
        assert yes(&(FirstClient.approval_word(&1, word) != :error)) == []
      end

      own = &FirstClient.approved_for_its_owner(%NodeService{kind: &1}, &2)
      assert yes(&match?({:ok, ^reason}, own.(&1, :desk_door))) == [:desk]

      for approve <- [nil, true, "desk_door"] do
        assert yes(&(own.(&1, approve) != :error)) == []
      end
    end
  end

  describe "a computer runner's door" do
    test "is the one kind no client may put, whatever else the call says" do
      assert yes(&(FirstClient.put_by_a_client(&1) == {:error, :server_only})) == [:vmrunner]
      assert yes(&(FirstClient.put_by_a_client(&1) == :ok)) == Kinds.names() -- [:vmrunner]
    end

    test "as a condition on a query, names the same kind" do
      query = from(service in NodeService, where: ^FirstClient.where_runner())
      {sql, [param]} = Ecto.Adapters.SQL.to_sql(:all, Sixnet.Repo, query)

      assert sql =~ ~s("kind" = $1)
      assert param == "vmrunner"
    end

    test "is the one word a heartbeat is asked about before the table" do
      words = Enum.map(Kinds.names(), &Atom.to_string/1)

      assert Enum.filter(words, &match?({:ok, _kind}, FirstClient.runner_word(&1))) == [
               "vmrunner"
             ]

      assert FirstClient.runner_word("vmrunner") == {:ok, :vmrunner}
      assert FirstClient.runner_word(:vmrunner) == :error
      assert FirstClient.runner_word(7) == :error
    end

    test "is what is checked against where a runner is registered" do
      assert yes(&FirstClient.runner_door?(%{kind: &1, organization_id: @install})) == [:vmrunner]
      assert yes(&FirstClient.runner_door?(%NodeService{kind: &1})) == [:vmrunner]
      # Nothing to check it in: not asked.
      refute FirstClient.runner_door?(%{kind: :vmrunner})
    end
  end

  describe "a network's Sites computer" do
    test "holds the one kind that is placed" do
      assert yes(&FirstClient.placed?(%NodeService{kind: &1})) == [:site_runtime]
      refute FirstClient.placed?(nil)
    end
  end

  # A kind is an atom only when it is one of the nine. A tenant's own kind is
  # a string, and so is any word an event carries: none is under these rules,
  # the three names spelled out included.
  describe "a word that arrived as data" do
    for word <- ~w(desk vmrunner site_runtime printer) do
      test "#{word}, as a string, is under none of the rules" do
        word = unquote(word)
        service = %NodeService{kind: word, desk_machine_id: @install, organization_id: @install}

        refute FirstClient.door?(service)
        refute FirstClient.names_install?(word)
        refute FirstClient.locks_install_links?(word)
        refute FirstClient.taken_over?(service, %{kind: word, desk_machine_id: @other})
        assert FirstClient.approval_word(word, "desk_door") == :error
        assert FirstClient.approved_for_its_owner(service, :desk_door) == :error
        assert FirstClient.put_by_a_client(word) == :ok
        refute FirstClient.runner_door?(service)
        refute FirstClient.placed?(service)
      end
    end
  end
end
