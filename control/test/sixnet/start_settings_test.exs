defmodule Sixnet.StartSettingsTest do
  # Puts the service's settings.
  use SixnetWeb.ConnCase, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import SixnetWeb.ApiHelpers, only: [without_database: 1]

  alias Sixnet.Release
  alias Sixnet.StartSettings

  # Stands where the repository does, and says so when anything asks it.
  defmodule Repository do
    def __adapter__, do: raise("the repository was asked")
    def config, do: raise("the repository was asked")
  end

  @under [platform_hostname: "gw.example.test", overlay_base_domain: "example.test"]
  @refusal ~s|OVERLAY_PLATFORM_HOSTNAME ("gw.example.test") must not be | <>
             ~s|OVERLAY_BASE_DOMAIN ("example.test") or a name under it|

  defp put_setting(key, value) do
    before = Application.fetch_env!(:sixnet, key)
    on_exit(fn -> Application.put_env(:sixnet, key, before) end)
    Application.put_env(:sixnet, key, value)
  end

  defp put_overlay(settings) do
    before = Application.fetch_env!(:sixnet, Sixnet.Overlay)
    put_setting(Sixnet.Overlay, Keyword.merge(before, settings))
  end

  # The node listener is off in test, and its settings are then not asked.
  defp put_listener(settings) do
    on = [enabled: true, ip: "127.0.0.1", port: 24_081, num_acceptors: 1, num_connections: 1]
    put_setting(:overlay, Keyword.merge(on, settings))
  end

  # The repository's settings as config/runtime.exs puts them in a release.
  defp put_database(url, pool_size \\ 1) do
    put_setting(Sixnet.Repo, url: url, pool_size: pool_size)
  end

  defp put_port(port) do
    endpoint = Application.fetch_env!(:sixnet, SixnetWeb.Endpoint)
    put_setting(SixnetWeb.Endpoint, Keyword.put(endpoint, :http, port: port))
  end

  defp times(log, line), do: length(String.split(log, line)) - 1

  describe "the settings as they come" do
    test "the command passes" do
      assert capture_io(fn -> assert Release.check_settings() == :ok end) == "the settings pass\n"
    end

    test "a start and the health answer have nothing to say", %{conn: conn} do
      assert capture_log(fn -> assert StartSettings.load!() == :ok end) == ""
      assert %{"settings" => "ok"} = conn |> get("/healthz") |> json_response(200)
    end
  end

  describe "the platform's name under the base domain" do
    setup do: put_overlay(@under)

    test "the command refuses, naming both settings" do
      error = assert_raise RuntimeError, fn -> Release.check_settings() end
      assert error.message == "these settings are refused:\n  - " <> @refusal
    end

    test "a start goes on, and logs one error naming both settings" do
      log = capture_log(fn -> assert StartSettings.load!() == :ok end)

      assert times(log, @refusal) == 1
      assert times(log, "[error]") == 1
    end

    test "migrations are reached, with the same one error" do
      put_setting(:ecto_repos, [Repository])

      log =
        capture_log(fn ->
          assert_raise RuntimeError, "the repository was asked", fn -> Release.migrate() end
        end)

      assert times(log, @refusal) == 1
    end

    test "the health answer says so, and still answers 200", %{conn: conn} do
      assert conn |> get("/healthz") |> json_response(200) ==
               %{"status" => "ok", "settings" => "refused"}
    end

    test "the health answer says so on a 503 too", %{conn: conn} do
      assert without_database(fn -> conn |> get("/healthz") |> json_response(503) end) ==
               %{"status" => "unavailable", "settings" => "refused"}
    end
  end

  describe "a switch of the node listener that is no word for on or off" do
    @switch ~s|OVERLAY_ENABLED must be true or 1, false or 0, or unset, not "TRUE". | <>
              "It is read as off"

    test "the command refuses, naming it, and a start and the health answer say so", ctx do
      put_listener(enabled: false, enabled_as_set: "TRUE")

      error = assert_raise RuntimeError, fn -> Release.check_settings() end
      assert error.message == "these settings are refused:\n  - " <> @switch

      log = capture_log(fn -> assert StartSettings.load!() == :ok end)
      assert times(log, @switch) == 1
      assert times(log, "[error]") == 1

      assert %{"status" => "ok", "settings" => "refused"} =
               ctx.conn |> get("/healthz") |> json_response(200)
    end

    test "migrations are reached, with the same one error" do
      put_setting(:ecto_repos, [Repository])
      put_listener(enabled: false, enabled_as_set: "TRUE")

      log =
        capture_log(fn ->
          assert_raise RuntimeError, "the repository was asked", fn -> Release.migrate() end
        end)

      assert {times(log, @switch), times(log, "[error]")} == {1, 1}
    end

    test "each of the two things a start goes on with is said" do
      put_overlay(@under)
      put_listener(enabled: false, enabled_as_set: "TRUE")
      assert StartSettings.refusals() == [@refusal, @switch]

      log = capture_log(fn -> assert StartSettings.load!() == :ok end)
      assert {times(log, @refusal), times(log, @switch), times(log, "[error]")} == {1, 1, 2}
    end

    test "is none of the words there are, nor none" do
      for word <- ["true", "1", "false", "0", nil] do
        put_listener(enabled: word in ~w(true 1), enabled_as_set: word)
        assert StartSettings.refusals() == []
      end

      for word <- ["yes", "on", "off", "no", "True", " true", "true\n", " ", "2"] do
        put_listener(enabled: false, enabled_as_set: word)
        assert ["OVERLAY_ENABLED must be " <> _rest] = StartSettings.refusals()
      end
    end
  end

  describe "a public record no World can have" do
    @address ~s|OVERLAY_PUBLIC_RECORDS: the record "a.example.test" has an invalid IP address | <>
               ~s|"nowhere". Each render fails|
    @name ~s|OVERLAY_PUBLIC_RECORDS: the record "b.test" is outside the base domain | <>
            ~s|"example.test". Each render fails|

    defp put_records(records),
      do: put_overlay(overlay_base_domain: "example.test", public_records: records)

    test "the command refuses each, and a start, a migration and the health answer say so",
         ctx do
      put_records([
        {"example.test", "192.0.2.1"},
        {"a.example.test", "nowhere"},
        {"b.test", "2001:db8::1"}
      ])

      error = assert_raise RuntimeError, fn -> Release.check_settings() end
      assert error.message == "these settings are refused:\n  - #{@address}\n  - #{@name}"

      put_setting(:ecto_repos, [Repository])

      migrate = fn ->
        assert_raise RuntimeError, "the repository was asked", fn -> Release.migrate() end
      end

      for run <- [fn -> assert StartSettings.load!() == :ok end, migrate] do
        log = capture_log(run)
        assert {times(log, @address), times(log, @name), times(log, "[error]")} == {1, 1, 2}
      end

      assert %{"status" => "ok", "settings" => "refused"} =
               ctx.conn |> get("/healthz") |> json_response(200)
    end

    test "has both sides said where both are wrong, and is one where either is empty" do
      put_records([{"b.test", "nowhere"}])
      assert [address, name] = StartSettings.refusals()
      assert address =~ "invalid IP address" and name =~ "outside the base domain"

      for record <- [{"", "192.0.2.1"}, {"a.example.test", ""}] do
        put_records([record])
        assert ["OVERLAY_PUBLIC_RECORDS: the record " <> _rest] = StartSettings.refusals()
      end
    end

    test "is one whose name is the base domain's but for its case or a final dot" do
      for name <- ["A.EXAMPLE.TEST", "a.example.test.", "Example.Test"] do
        put_records([{name, "192.0.2.1"}])
        assert [said] = StartSettings.refusals()
        assert said =~ "the record #{inspect(name)} is outside the base domain"
      end
    end

    test "is said once where it is set twice, and with no control character as it is" do
      record = {"\e[31m.b.test", "192.0.2.1"}
      put_records([record, record, {"a.example.test", "\e[31m"}])

      assert [name, address] = StartSettings.refusals()
      assert name =~ ~S|"\e[31m.b.test"| and address =~ ~S|"\e[31m"|
      refute name =~ "\e" or address =~ "\e"

      log = capture_log(fn -> StartSettings.load!() end)
      assert {times(log, name), times(log, address), times(log, "[error]")} == {1, 1, 2}
    end

    test "is none that a render takes" do
      for records <- [[], [{"example.test", "192.0.2.1"}, {"a.b.example.test", "2001:db8::1"}]] do
        put_records(records)
        assert StartSettings.refusals() == []
      end
    end
  end

  # By a setting no other of the checks reads, so each is missed if it is gone.
  for {key, settings, said} <- [
        {Sixnet.Overlay.ComputerRunners, [runners: "nope"], "COMPUTER_RUNNERS"},
        {Sixnet.Overlay, [derp_relay_regions: "nope"], "OVERLAY_DERP_RELAY_REGIONS"},
        {Sixnet.Overlay.DerpMetricsWorker, [token: "a", tokens: "900=b"],
         "OVERLAY_DERP_OPERATIONS_TOKENS"}
      ] do
    test "a start stops on #{said}, and the command names it" do
      before = Application.fetch_env!(:sixnet, unquote(key))
      put_setting(unquote(key), Keyword.merge(before, unquote(settings)))

      error = assert_raise ArgumentError, fn -> Sixnet.Application.start(:normal, []) end
      assert error.message =~ unquote(said)

      error = assert_raise RuntimeError, fn -> Release.check_settings() end
      assert error.message =~ unquote(said)
    end
  end

  test "the command names every setting that is refused" do
    put_overlay(@under)
    put_listener(ip: "nowhere")
    put_setting(Sixnet.Vault, key: "not base64!")

    error = assert_raise RuntimeError, fn -> Release.check_settings() end

    assert error.message =~ @refusal
    assert error.message =~ ~s|overlay bind ip is not an address: "nowhere"|
    assert error.message =~ "SIXNET_ENCRYPTION_KEY is not base64"
    refute error.message =~ "not base64!"
  end

  @pool_refusal "POOL_SIZE, or a pool_size in DATABASE_URL, must be 1 or more, not "
  @database_refusal "DATABASE_URL is not an address such as ecto://USER:PASS@HOST/DATABASE"

  describe "what the command asks for a library" do
    test "a database address is taken that names a host and a database" do
      for url <- ["ecto://user:pass@db.example/name", "ecto://db.example/name?ssl=true"] do
        put_database(url)
        assert StartSettings.refusals() == []
      end
    end

    test "any other is refused, and neither it nor its password is said" do
      for url <- [
            "",
            " ",
            "postgres",
            "ecto://user:s3cret@db.example",
            "ecto://user:s3cret@db.example/",
            "ecto://user:s3cret@db.example/a/b",
            "ecto://user:s3cret@/name/",
            "ecto://user:s3cret@db.example/name?pool_size=x"
          ] do
        put_database(url)
        error = assert_raise RuntimeError, fn -> Release.check_settings() end
        assert error.message == "these settings are refused:\n  - " <> @database_refusal
      end
    end

    # A start opens the database by the same settings.
    for {what, command} <- [
          {"a start", quote(do: Sixnet.Repo.config())},
          {"the migrations", quote(do: Release.migrate())},
          {"taking them back", quote(do: Release.rollback(Sixnet.Repo, 1))},
          {"another command", quote(do: Release.create_tenant("name"))}
        ] do
      test "an address that cannot be read is refused by #{what} without printing it" do
        for url <- [
              "postgres//user:s3cret@db.example/name",
              "ecto://user:s3cret@db.example",
              "ecto://user:s3cret@db.example/name?ssl=yes",
              "ecto:///user:s3cret@db.example",
              "ecto://user:s3cret@db.example/name?pool_size=x"
            ] do
          put_database(url)
          error = assert_raise RuntimeError, fn -> unquote(command) end
          assert error.message == @database_refusal
        end
      end
    end

    test "the pool has a connection, whichever setting says how many" do
      for size <- [0, -1] do
        put_database("ecto://db.example/name", size)
        assert StartSettings.refusals() == [@pool_refusal <> "#{size}"]
      end

      put_database("ecto://db.example/name?pool_size=0", 5)
      assert StartSettings.refusals() == [@pool_refusal <> "0"]
    end

    test "a port is one a client can dial" do
      for port <- [1, 65_535] do
        put_port(port)
        put_listener(port: port)
        assert StartSettings.refusals() == []
      end

      for port <- [-1, 0, 65_536] do
        put_port(port)
        put_listener(port: port)

        assert StartSettings.refusals() == [
                 "PORT must be from 1 to 65535, not #{port}",
                 "OVERLAY_PORT must be from 1 to 65535, not #{port}"
               ]
      end
    end

    test "the node listener accepts and holds a connection" do
      for count <- [0, -1] do
        put_listener(num_acceptors: count, num_connections: count)

        assert StartSettings.refusals() == [
                 "OVERLAY_NUM_ACCEPTORS must be 1 or more, not #{count}",
                 "OVERLAY_NUM_CONNECTIONS must be 1 or more, not #{count}"
               ]
      end
    end

    test "the node listener's settings are not asked where it is off" do
      put_listener(
        enabled: false,
        ip: "nowhere",
        port: 0,
        num_acceptors: 0,
        num_connections: 0
      )

      assert StartSettings.refusals() == []
    end

    test "a start asks none of them" do
      put_database("")
      put_port(0)
      put_listener(port: 0, num_connections: 0)

      assert capture_log(fn -> assert StartSettings.load!() == :ok end) == ""
    end
  end

  test "the command asks no repository and starts nothing" do
    put_setting(:ecto_repos, [Repository])
    applications = Application.started_applications()
    children = Supervisor.which_children(Sixnet.Supervisor)

    capture_io(fn -> assert Release.check_settings() == :ok end)

    assert Application.started_applications() == applications
    assert Supervisor.which_children(Sixnet.Supervisor) == children
  end
end
