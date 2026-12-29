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
      for repo <- [Refusing, Raising] do
        assert ServiceKinds.clashes(repo) == {:error, :unreachable}

        assert_raise RuntimeError, ~r/could not be asked/, fn ->
          ServiceKinds.refuse_clashes!(repo)
        end
      end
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
      unreachable = {:error, :unreachable}

      log =
        capture_log([level: :info], fn ->
          assert {:ok, pid} = start([unreachable, unreachable, unreachable, {:ok, []}])
          assert is_pid(pid)
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
        end)

      assert log =~ "[warning] the database could not be asked"
      assert log =~ "starting, and asking again until it answers"
      assert log =~ "no tenant's kind of service bears a name the control plane defines"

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
                   start([{:error, :unreachable}, {:error, :unreachable}, {:ok, [clash]}])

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
        {:ok, state} = NameCheck.init(ask: fn -> {:error, :unreachable} end, first_wait: 2_000)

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
