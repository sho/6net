defmodule Sixnet.Overlay.ServiceKindsTest do
  @moduledoc """
  The setting that lets tenants define kinds of service, and what keeps a
  release from serving where a tenant's kind bears a name the control plane
  defines: the nine names held where they are, the statement that finds a
  clash, the check that asks it when the system starts and the one that asks
  it after the migrations.
  """

  # Renames a table inside its transaction and sets the environment, which
  # every test shares.
  use Sixnet.DataCase, async: false

  import ExUnit.CaptureLog

  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.ServiceKind
  alias Sixnet.Overlay.ServiceKinds
  alias Sixnet.Overlay.ServiceKinds.NameCheck
  alias Sixnet.Repo
  alias Sixnet.Tenants

  @runtime Path.expand("../../../config/runtime.exs", __DIR__)

  defp tenant! do
    {:ok, tenant, _credential} = Tenants.create("tenant-#{System.unique_integer([:positive])}")
    tenant
  end

  # A definition under a name the changeset refuses, as a release that later
  # took that name into the table would find it.
  defp defined_before!(tenant, name) do
    now = DateTime.utc_now()

    Repo.insert_all("service_kinds", [
      %{
        id: Ecto.UUID.bingenerate(),
        tenant_id: Ecto.UUID.dump!(tenant.id),
        name: name,
        reach: "open",
        carry: "none",
        inserted_at: now,
        updated_at: now
      }
    ])

    {tenant.id, name}
  end

  describe "the names the control plane defines" do
    test "are these nine, and no release adds one while tenants can define their own" do
      assert Kinds.names() ==
               [:db, :preview, :egress, :api, :gateway, :ssh, :desk, :vmrunner, :site_runtime],
             """
             Sixnet.Overlay.Kinds' table has a name it did not have.

             A tenant may already have defined a kind of that name
             (Sixnet.Overlay.ServiceKind), and its services under it would be
             read by the table from now on, with answers the tenant never
             chose. So the table takes no new name while tenants can define
             their own. A release that holds one does not start and its
             migration step fails wherever a tenant has the name
             (Sixnet.Overlay.ServiceKinds.clashes/1).
             """
    end
  end

  describe "clashes/1" do
    test "none where no definition bears one of the nine names, however many there are" do
      tenant = tenant!()
      for name <- ~w(printer apis api_ a), do: {:ok, _kind} = define(tenant, name)

      assert ServiceKinds.clashes() == {:ok, []}
      assert ServiceKinds.refuse_clashes!() == :ok
    end

    test "each tenant and word where one does, retired or not, in one statement" do
      [one, two] = [tenant!(), tenant!()]
      {:ok, _kind} = define(one, "printer")

      clashes = [
        defined_before!(one, "api"),
        defined_before!(two, "api"),
        defined_before!(two, "desk")
      ]

      Repo.update_all(from(k in ServiceKind, where: k.name == "desk"),
        set: [retired_at: DateTime.utc_now()]
      )

      assert {:ok, found} = ServiceKinds.clashes()
      assert Enum.sort(found) == Enum.sort(clashes)

      error = assert_raise RuntimeError, fn -> ServiceKinds.refuse_clashes!() end

      for {tenant_id, name} <- clashes do
        assert error.message =~
                 "tenant #{tenant_id} has defined a kind of service named #{inspect(name)}"
      end

      refute error.message =~ "printer"
    end

    test "a database with no such table yet holds no definition: no clash" do
      Repo.query!("ALTER TABLE service_kinds RENAME TO service_kinds_not_yet")

      assert ServiceKinds.clashes() == {:ok, []}
      assert ServiceKinds.refuse_clashes!() == :ok

      # And the transaction is still good for the next statement.
      assert %{rows: [[1]]} = Repo.query!("SELECT 1")
    end

    defmodule Refusing do
      def query(_statement, _params),
        do: {:error, %DBConnection.ConnectionError{message: "connection refused"}}
    end

    defmodule Raising do
      def query(_statement, _params),
        do: raise(DBConnection.ConnectionError, message: "connection not available")
    end

    test "a database that cannot be asked is said to be that, and never read as no clash" do
      for {repo, said} <- [
            {Refusing, "connection refused"},
            {Raising, "connection not available"}
          ] do
        assert {:error, {:unreachable, %DBConnection.ConnectionError{message: ^said}}} =
                 ServiceKinds.clashes(repo)

        assert_raise RuntimeError, ~r/could not be asked.*: #{said}/, fn ->
          ServiceKinds.refuse_clashes!(repo)
        end
      end
    end

    defmodule Saying do
      # A server that answers the statement with the SQLSTATE the test names.
      def query(_statement, _params) do
        {:error,
         %Postgrex.Error{
           postgres: %{
             pg_code: Process.get(:sqlstate),
             code: :stubbed,
             message: "the server says"
           }
         }}
      end
    end

    defmodule Passing do
      def query(_statement, _params) do
        postgres = %{code: Process.get(:code), pg_code: "", message: "", severity: "ERROR"}
        {:error, %Postgrex.Error{postgres: postgres}}
      end
    end

    test "a lock that was not had, and a deadlock, are raised as they are, for the migrations" do
      for code <- [:lock_not_available, :deadlock_detected] do
        Process.put(:code, code)
        error = assert_raise Postgrex.Error, fn -> ServiceKinds.refuse_clashes!(Passing) end
        assert error.postgres.code == code
      end
    end

    test "a server that cannot answer now cannot be asked; one that refuses the statement has refused it" do
      for {sqlstate, why} <- [
            # Connection exception, insufficient resources, operator intervention.
            {"08006", :unreachable},
            {"08P01", :unreachable},
            {"53300", :unreachable},
            {"53100", :unreachable},
            {"57P01", :unreachable},
            {"57P03", :unreachable},
            {"57014", :unreachable},
            # The statement itself: no such column, not allowed, not understood,
            # and whatever else is not one of those three classes.
            {"42703", :failed},
            {"42501", :failed},
            {"42601", :failed},
            {"25006", :failed},
            {"XX000", :failed},
            {"0A000", :failed}
          ] do
        Process.put(:sqlstate, sqlstate)
        assert {:error, {^why, %Postgrex.Error{}}} = ServiceKinds.clashes(Saying), sqlstate

        assert_raise RuntimeError, ~r/could not be asked.*: .*the server says/, fn ->
          ServiceKinds.refuse_clashes!(Saying)
        end
      end

      # An error that says nothing of the server is no connection's.
      defmodule Mute do
        def query(_statement, _params), do: {:error, %Postgrex.Error{message: "no such type"}}
      end

      assert {:error, {:failed, %Postgrex.Error{}}} = ServiceKinds.clashes(Mute)
    end

    test "the real statement, refused by the real database: a column that is not there" do
      Repo.query!("ALTER TABLE service_kinds RENAME COLUMN name TO name_before")

      assert {:error, {:failed, %Postgrex.Error{postgres: %{code: :undefined_column}}}} =
               ServiceKinds.clashes()

      assert_raise RuntimeError, ~r/could not be asked.*name/, fn ->
        ServiceKinds.refuse_clashes!()
      end

      capture_log(fn ->
        assert {:stop, {:name_check_refused, said}} = NameCheck.init([])
        assert said =~ "name"
      end)
    end
  end

  describe "the check when the system starts" do
    # The tests log from `warning` up; what the check says when all is well is
    # `info`, as a deployment logs it.
    setup do
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)
    end

    # Answers in turn, one a question, and says each time it was asked.
    defp asking(answers) do
      test = self()
      {:ok, script} = Agent.start_link(fn -> answers end)

      fn ->
        send(test, :asked)

        Agent.get_and_update(script, fn
          [answer] -> {answer, [answer]}
          [answer | rest] -> {answer, rest}
        end)
      end
    end

    # What `clashes/1` answers where it was not answered, with what was said.
    defp unreachable(said),
      do: {:error, {:unreachable, %DBConnection.ConnectionError{message: said}}}

    defp refused(said), do: {:error, {:failed, %Postgrex.Error{message: said}}}

    defp start(answers, opts \\ []) do
      test = self()

      opts =
        Keyword.merge(
          [
            ask: asking(answers),
            stop: fn -> send(test, :stopped) end,
            first_wait: 5,
            longest_wait: 20
          ],
          opts
        )

      start_supervised({NameCheck, opts})
    end

    test "answered at start with no clash: it says so once and is not started" do
      log =
        capture_log([level: :info], fn ->
          assert start([{:ok, []}]) == {:ok, :undefined}
        end)

      assert log =~ "no tenant's kind of service bears a name the control plane defines"
      assert_received :asked
      refute_receive :asked, 60
      refute_received :stopped
    end

    test "answered at start with a clash: each is logged at error and the start is refused" do
      clashes = [{Ecto.UUID.generate(), "api"}, {Ecto.UUID.generate(), "desk"}]

      log =
        capture_log(fn ->
          assert {:error, {{:reserved_kind_names, ^clashes}, _child}} = start([{:ok, clashes}])
        end)

      for {tenant_id, name} <- clashes do
        assert log =~
                 "[error] tenant #{tenant_id} has defined a kind of service named #{inspect(name)}"
      end

      refute_received :stopped
    end

    test "not answered at start: the start goes on, and it asks until it is answered with no clash" do
      unreachable = unreachable("connection refused")

      log =
        capture_log([level: :info], fn ->
          assert {:ok, pid} = start([unreachable, unreachable, unreachable, {:ok, []}])
          assert is_pid(pid)
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
        end)

      assert log =~ "[warning] the database could not be asked"
      assert log =~ "(connection refused); starting, and asking again until it answers"
      assert log =~ "no tenant's kind of service bears a name the control plane defines"

      # Each time it was not answered again it said so, with the count, the
      # error and the wait: the second and third of the four times it asked.
      assert log =~
               "[warning] asked 2 times, and the database still cannot be asked whether a " <>
                 "tenant's kind of service bears a name the control plane defines " <>
                 "(connection refused); asking again in 10 ms"

      assert log =~ "[warning] asked 3 times"
      assert log =~ "(connection refused); asking again in 20 ms"
      refute log =~ "asked 4 times"

      # Asked four times and no more, and nothing was stopped.
      for _ <- 1..4, do: assert_received(:asked)
      refute_receive :asked, 60
      refute_received :stopped
    end

    test "not answered at start, then answered with a clash: logged at error and the system stopped" do
      clash = {Ecto.UUID.generate(), "vmrunner"}

      log =
        capture_log(fn ->
          assert {:ok, pid} =
                   start([unreachable("tcp closed"), unreachable("tcp closed"), {:ok, [clash]}])

          ref = Process.monitor(pid)
          assert_receive :stopped, 1_000
          assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
        end)

      assert log =~
               "[error] tenant #{elem(clash, 0)} has defined a kind of service named \"vmrunner\""

      assert log =~ "[error] stopping"

      # Asked three times and no more.
      for _ <- 1..3, do: assert_received(:asked)
      refute_receive :asked, 60
    end

    test "it waits twice as long each time, and no longer than the longest" do
      capture_log(fn ->
        {:ok, state} = NameCheck.init(ask: fn -> unreachable("no route") end, first_wait: 2_000)

        waits =
          state
          |> Stream.iterate(fn state ->
            {:noreply, state} = NameCheck.handle_info(:ask, state)
            state
          end)
          |> Enum.take(7)
          |> Enum.map(& &1.wait)

        # The wait before each next question, after the first of two seconds.
        assert waits == [4_000, 8_000, 16_000, 32_000, 60_000, 60_000, 60_000]
      end)
    end

    test "a statement the database refuses at start: the error is logged and the start refused" do
      log =
        capture_log(fn ->
          assert {:error, {{:name_check_refused, "permission denied for table service_kinds"}, _}} =
                   start([refused("permission denied for table service_kinds")])
        end)

      assert log =~
               "[error] the database refused the question whether a tenant's kind of service " <>
                 "bears a name the control plane defines: permission denied for table " <>
                 "service_kinds; a release does not start while it cannot tell"

      # Asked once, and never again: asking again would be refused again.
      assert_received :asked
      refute_receive :asked, 60
      refute_received :stopped
    end

    test "not answered at start, then refused: logged at error each time with the count, asked again, and nothing is stopped" do
      refused = refused("column \"name\" does not exist")

      log =
        capture_log([level: :info], fn ->
          assert {:ok, pid} =
                   start([unreachable("tcp closed"), refused, refused, {:ok, []}])

          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
        end)

      for {asked, wait} <- [{2, 10}, {3, 20}] do
        assert log =~
                 "[error] the database refused the question whether a tenant's kind of service " <>
                   "bears a name the control plane defines: column \"name\" does not exist; " <>
                   "asked #{asked} times, asking again in #{wait} ms"
      end

      # A system that serves is not stopped for an error that is not a clash,
      # and the check went on until it was answered.
      refute_received :stopped
      refute log =~ "stopping"
      assert log =~ "no tenant's kind of service bears a name the control plane defines"
      for _ <- 1..4, do: assert_received(:asked)
      refute_receive :asked, 60
    end

    test "refused at a retry and then answered with a clash: the clash does what a clash does" do
      clash = {Ecto.UUID.generate(), "api"}

      log =
        capture_log(fn ->
          assert {:ok, pid} =
                   start([
                     unreachable("tcp closed"),
                     refused("permission denied"),
                     {:ok, [clash]}
                   ])

          ref = Process.monitor(pid)
          assert_receive :stopped, 1_000
          assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
        end)

      assert log =~ "[error] tenant #{elem(clash, 0)} has defined a kind of service named \"api\""
      assert log =~ "[error] stopping"
    end

    test "it asks the real statement, on or off: a clash in the table refuses the start" do
      clash = defined_before!(tenant!(), "ssh")
      before = Application.fetch_env!(:sixnet, :service_kinds)
      on_exit(fn -> Application.put_env(:sixnet, :service_kinds, before) end)

      for setting <- [true, false] do
        Application.put_env(:sixnet, :service_kinds, setting)

        capture_log(fn ->
          assert NameCheck.init([]) == {:stop, {:reserved_kind_names, [clash]}}
        end)
      end
    end

    test "it starts straight after the repository, before whatever runs a job or takes a request" do
      children =
        for child <- Sixnet.Application.children() do
          case child do
            {module, _arg} -> module
            %{id: id} -> id
            module -> module
          end
        end

      assert [SixnetWeb.Telemetry, Sixnet.Vault, Sixnet.Repo, NameCheck | later] = children
      assert Oban in later
      assert SixnetWeb.Endpoint in later
      assert NameCheck.child_spec([]).restart == :transient
    end
  end

  describe "the check after the migrations" do
    test "Sixnet.Release.migrate/0 fails where a tenant's kind bears one of the nine names" do
      assert [{:ok, _, _}] = Sixnet.Release.migrate()

      {tenant_id, _name} = defined_before!(tenant!(), "gateway")

      assert_raise RuntimeError,
                   ~r/does not serve this database: tenant #{tenant_id} has defined a kind of service named "gateway"/,
                   fn -> Sixnet.Release.migrate() end
    end
  end

  describe "SERVICE_KINDS" do
    setup do
      env = System.get_env("SERVICE_KINDS")

      on_exit(fn ->
        if env, do: System.put_env("SERVICE_KINDS", env), else: System.delete_env("SERVICE_KINDS")
      end)
    end

    # What config/runtime.exs sets, given this value; `:unset` where it sets nothing.
    defp read(value) do
      if value,
        do: System.put_env("SERVICE_KINDS", value),
        else: System.delete_env("SERVICE_KINDS")

      @runtime
      |> Config.Reader.read!(env: :test)
      |> Keyword.fetch!(:sixnet)
      |> Keyword.get(:service_kinds, :unset)
    end

    test "unset or blank it sets nothing, and tenants may define no kind" do
      for blank <- [nil, "", " \n"], do: assert(read(blank) == :unset)

      before = Application.fetch_env!(:sixnet, :service_kinds)
      on_exit(fn -> Application.put_env(:sixnet, :service_kinds, before) end)
      Application.delete_env(:sixnet, :service_kinds)

      refute ServiceKinds.enabled?()
    end

    test "true or 1 turns it on, false or 0 off, trimmed" do
      for on <- ["true", "1", " true\n"], do: assert(read(on) == true)
      for off <- ["false", "0", "false "], do: assert(read(off) == false)
    end

    test "any other value stops the start, and says what it was" do
      for value <- ["yes", "on", "TRUE", "True", "enabled", "2", "tru", "true,false"] do
        assert_raise RuntimeError,
                     "SERVICE_KINDS must be true or false, not #{inspect(value)}",
                     fn ->
                       read(value)
                     end
      end
    end

    test "only true is on" do
      before = Application.fetch_env!(:sixnet, :service_kinds)
      on_exit(fn -> Application.put_env(:sixnet, :service_kinds, before) end)

      for {value, on?} <- [
            {true, true},
            {false, false},
            {nil, false},
            {"true", false},
            {1, false}
          ] do
        Application.put_env(:sixnet, :service_kinds, value)
        assert ServiceKinds.enabled?() == on?
      end
    end
  end

  defp define(tenant, name), do: ServiceKinds.define(tenant, name, %{"reach" => "open"})
end
