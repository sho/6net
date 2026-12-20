defmodule Sixnet.RuntimeConfigTest do
  # Sets the environment and the application's settings, which all tests share.
  use ExUnit.Case, async: false

  alias Sixnet.Overlay.NodeUpdate
  alias Sixnet.Urls

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @settings [
    {"BASE_URL", :base_url},
    {"CONNECTOR_MIN_VERSION", :connector_min_version},
    {"NODE_RELEASE_DIR", :node_release_dir}
  ]

  setup do
    before =
      for {name, key} <- @settings,
          do: {name, System.get_env(name), key, Application.fetch_env(:sixnet, key)}

    for {name, key} <- @settings do
      System.delete_env(name)
      Application.delete_env(:sixnet, key)
    end

    on_exit(fn ->
      for {name, env, key, setting} <- before do
        if env, do: System.put_env(name, env), else: System.delete_env(name)

        case setting do
          {:ok, value} -> Application.put_env(:sixnet, key, value)
          :error -> Application.delete_env(:sixnet, key)
        end
      end
    end)
  end

  # What config/runtime.exs sets of the three, given this environment.
  defp read(env) do
    System.put_env(env)

    @runtime
    |> Config.Reader.read!(env: :test)
    |> Keyword.fetch!(:sixnet)
    |> Keyword.take(for {_name, key} <- @settings, do: key)
  end

  test "unset or blank, they are left to their defaults" do
    assert read(%{}) == []

    for blank <- ["", " \n"] do
      assert read(for {name, _key} <- @settings, do: {name, blank}) == []
    end

    assert Urls.base_url() == "http://localhost:4000"
  end

  @tag :tmp_dir
  test "they are what a node is told to run", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "VERSION"), "0.1.40\n")

    settings =
      read(%{
        "BASE_URL" => " https://control.example/ \n",
        "CONNECTOR_MIN_VERSION" => " 0.1.30\n",
        "NODE_RELEASE_DIR" => " #{dir}\n"
      })

    Application.put_all_env(sixnet: settings)

    assert Urls.base_url() == "https://control.example"

    assert NodeUpdate.current() == %{
             latest_version: "0.1.40",
             min_version: "0.1.30",
             manifest_url: "https://control.example/downloads/connector/manifest"
           }
  end

  test "BASE_URL may be http on this machine only" do
    for url <- ~w(https://control.example:8443 http://localhost:4000 http://127.0.0.1:4000
                  http://[::1]:4000 http://control.localhost) do
      assert read(%{"BASE_URL" => url <> "/"}) == [base_url: url]
    end

    for url <- ~w(http://control.example control.example ftp://control.example https:// /
                  https://user:pass@control.example https://control.example?a=b
                  https://control.example#a) do
      assert_raise RuntimeError, ~r/BASE_URL must be/, fn -> read(%{"BASE_URL" => url}) end
    end
  end
end
