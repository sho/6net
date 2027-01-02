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
    put_setting(:overlay, enabled: true, ip: "nowhere")
    put_setting(Sixnet.Vault, key: "not base64!")

    error = assert_raise RuntimeError, fn -> Release.check_settings() end

    assert error.message =~ @refusal
    assert error.message =~ ~s|overlay bind ip is not an address: "nowhere"|
    assert error.message =~ "SIXNET_ENCRYPTION_KEY is not base64"
    refute error.message =~ "not base64!"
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
