defmodule Sixnet.RuntimeConfigTest do
  # Sets the environment and the application's settings, which all tests share.
  use ExUnit.Case, async: false

  alias Sixnet.Overlay.NodeUpdate
  alias Sixnet.Urls

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @settings [
    {"BASE_URL", :base_url},
    {"CONNECTOR_MIN_VERSION", :connector_min_version},
    {"CONNECTOR_LATEST_VERSION", :connector_latest_version},
    {"CONNECTOR_MANIFEST_URL", :connector_manifest_url},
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

  @fixtures Path.expand("../fixtures/connector", __DIR__)

  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!()

  # What config/runtime.exs sets of these, given this environment.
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

    # And with nothing set, a node is told of no update.
    assert NodeUpdate.current() == %{latest_version: nil, min_version: nil, manifest_url: nil}
  end

  @manifest "https://github.com/sho/6net/releases/download/client/v0.1.40/manifest.json"

  @tag :tmp_dir
  test "they are what a node is told to run", %{tmp_dir: dir} do
    # What this deployment holds on disk is not what a node is told to run.
    File.write!(Path.join(dir, "VERSION"), "0.1.39\n")

    settings =
      read(%{
        "BASE_URL" => " https://control.example/ \n",
        "CONNECTOR_MIN_VERSION" => " 0.1.30\n",
        "CONNECTOR_LATEST_VERSION" => " 0.1.40\n",
        "CONNECTOR_MANIFEST_URL" => " #{@manifest}\n",
        "NODE_RELEASE_DIR" => " #{dir}\n"
      })

    Application.put_all_env(sixnet: settings)

    assert Urls.base_url() == "https://control.example"

    assert NodeUpdate.current() == %{
             latest_version: "0.1.40",
             min_version: "0.1.30",
             manifest_url: @manifest
           }
  end

  test "CONNECTOR_LATEST_VERSION must be a version" do
    for version <- ~w(0.4.0 1.0.0-rc.1) do
      assert read(%{"CONNECTOR_LATEST_VERSION" => version}) == [connector_latest_version: version]
    end

    for version <- ~w(v0.4.0 0.4 latest client/v0.4.0) do
      assert_raise RuntimeError, ~r/CONNECTOR_LATEST_VERSION must be/, fn ->
        read(%{"CONNECTOR_LATEST_VERSION" => version})
      end
    end
  end

  # The client's suite reads the same file (internal/version), so a version
  # is one to both or to neither.
  test "CONNECTOR_LATEST_VERSION is a version by the grammar the client reads" do
    %{"ascending" => groups, "invalid" => invalid} = fixture("versions.json")

    for version <- List.flatten(groups) do
      assert read(%{"CONNECTOR_LATEST_VERSION" => version}) == [connector_latest_version: version]
    end

    # The setting is trimmed before it is read, so a blank one is unset and a
    # padded one is the version inside it.
    for version <- invalid, String.trim(version) == version, version != "" do
      assert_raise RuntimeError, ~r/CONNECTOR_LATEST_VERSION must be/, fn ->
        read(%{"CONNECTOR_LATEST_VERSION" => version})
      end
    end
  end

  test "CONNECTOR_MANIFEST_URL must be an https address, beside a version" do
    assert read(%{"CONNECTOR_LATEST_VERSION" => "0.1.40", "CONNECTOR_MANIFEST_URL" => @manifest}) ==
             [connector_latest_version: "0.1.40", connector_manifest_url: @manifest]

    for url <- ~w(http://releases.example/manifest.json releases.example/manifest.json
                  /downloads/connector/manifest https:// file:///manifest.json
                  https://user:pass@releases.example/manifest.json
                  https://releases.example/manifest.json#a
                  https://releases.example/manifest.json?track=stable
                  https://releases.example:0/manifest.json
                  https://releases.example:65536/manifest.json
                  https://169.254.169.254/manifest.json
                  https://127.0.0.1:8443/manifest.json) do
      assert_raise RuntimeError, ~r/CONNECTOR_MANIFEST_URL must be/, fn ->
        read(%{"CONNECTOR_LATEST_VERSION" => "0.1.40", "CONNECTOR_MANIFEST_URL" => url})
      end
    end

    # read/1 adds to the environment, so the version above is taken away first.
    System.delete_env("CONNECTOR_LATEST_VERSION")

    assert_raise RuntimeError, ~r/set CONNECTOR_LATEST_VERSION too/, fn ->
      read(%{"CONNECTOR_MANIFEST_URL" => @manifest})
    end
  end

  # The client's suite reads the same file (internal/advert), so an
  # address is a manifest's to both or to neither, and the client's ".sig" is
  # always on the end of a path.
  test "CONNECTOR_MANIFEST_URL is an address by the grammar the client fetches" do
    %{"accepted" => accepted, "rejected" => rejected} = fixture("manifest_urls.json")
    version = [connector_latest_version: "0.1.40"]

    set = fn url ->
      read(%{"CONNECTOR_LATEST_VERSION" => "0.1.40", "CONNECTOR_MANIFEST_URL" => url})
    end

    for %{"url" => url, "signature" => signature} <- accepted do
      assert set.(url) == version ++ [connector_manifest_url: url]
      assert signature == url <> ".sig"
    end

    accepted = MapSet.new(accepted, & &1["url"])

    for %{"url" => url, "why" => why} <- rejected do
      # The setting is trimmed before it is read. A blank one is unset, and a
      # padded one is the address inside it, which a node is then sent bare.
      case String.trim(url) do
        "" ->
          assert set.(url) == version

        ^url ->
          assert_raise RuntimeError, ~r/CONNECTOR_MANIFEST_URL must be/, fn -> set.(url) end

        inside ->
          assert inside in accepted, "#{inspect(url)} (#{why}) is neither refused nor an address"
          assert set.(url) == version ++ [connector_manifest_url: inside]
      end
    end
  end

  # The client keeps its own copy of each file both suites read. Two copies
  # that differ are two contracts, so in a checkout that has both they are the
  # same bytes. The client's suite makes the same comparison from its side.
  test "the fixtures the client also reads are the client's bytes" do
    theirs = Path.expand("../../../client/internal/contracttest/testdata/connector", __DIR__)

    for name <- ~w(manifest_urls.json versions.json), File.exists?(Path.join(theirs, name)) do
      assert File.read!(Path.join(theirs, name)) == File.read!(Path.join(@fixtures, name)),
             "#{name} differs from client/internal/contracttest/testdata/connector/#{name}"
    end
  end

  @config Path.expand("../../config/config.exs", __DIR__)

  # Every job that runs can hold a connection, and renders that wait for the
  # render lock hold theirs for as long as they wait. What is left is all that
  # requests and the health check have. A queue's limit raised is a pool to
  # raise with it.
  test "the pool has connections to spare when every queue is full" do
    queues = Config.Reader.read!(@config, env: :prod)[:sixnet][Oban][:queues]
    pool = &production(%{"POOL_SIZE" => &1})[Sixnet.Repo][:pool_size]

    assert Keyword.keys(queues) == [:overlay, :maintenance]
    assert pool.(nil) - Enum.sum(Keyword.values(queues)) >= 4

    # One that is set is taken as it is.
    assert pool.("7") == 7
  end

  # What config/runtime.exs sets in production, given this environment and what
  # it cannot do without.
  defp production(env) do
    env =
      Map.merge(
        %{
          "DATABASE_URL" => "ecto://localhost/none",
          "SECRET_KEY_BASE" => String.duplicate("k", 64),
          "OVERLAY_INGRESS_SECRET" => String.duplicate("i", 32),
          "OVERLAY_HEAD_SHARED_SECRET" => String.duplicate("h", 32)
        },
        env
      )

    before = Map.new(env, fn {name, _value} -> {name, System.get_env(name)} end)
    on_exit(fn -> System.put_env(before) end)

    System.put_env(env)
    Config.Reader.read!(@runtime, env: :prod)[:sixnet]
  end

  # What the network's names are, given this environment.
  defp network(env) do
    names = ~w(OVERLAY_BASE_DOMAIN OVERLAY_PLATFORM_HOSTNAME OVERLAY_PUBLIC_RECORDS)
    before = Map.new(names, &{&1, System.get_env(&1)})
    on_exit(fn -> System.put_env(before) end)

    System.put_env(Map.merge(Map.new(names, &{&1, nil}), env))

    settings = Config.Reader.read!(@runtime, env: :test)[:sixnet][Sixnet.Overlay]
    {settings[:overlay_base_domain], settings[:platform_hostname], settings[:public_records]}
  end

  test "white space around the network's names and records is no part of them" do
    records = [{"a.example.test", "192.0.2.1"}, {"b.example.test", "2001:db8::1"}]

    for {base, platform, public} <- [
          {"example.test", "gw.example", "a.example.test=192.0.2.1,b.example.test=2001:db8::1"},
          {" example.test\n", "\tgw.example\r\n",
           " a.example.test = 192.0.2.1 ,\n b.example.test\t=\t2001:db8::1\n"}
        ] do
      assert network(%{
               "OVERLAY_BASE_DOMAIN" => base,
               "OVERLAY_PLATFORM_HOSTNAME" => platform,
               "OVERLAY_PUBLIC_RECORDS" => public
             }) == {"example.test", "gw.example", records}
    end
  end

  test "a piece of the public records is a name and an address, or empty" do
    one = [{"a.example.test", "192.0.2.1"}]

    for public <- [
          "a.example.test=192.0.2.1,",
          "a.example.test=192.0.2.1, ",
          ", ,a.example.test=192.0.2.1"
        ] do
      assert {_base, _platform, ^one} = network(%{"OVERLAY_PUBLIC_RECORDS" => public})
    end

    assert {_base, _platform, []} = network(%{"OVERLAY_PUBLIC_RECORDS" => " , "})

    for piece <- ["b.example.test", "b.example.test=192.0.2.2=192.0.2.3"] do
      said = "OVERLAY_PUBLIC_RECORDS must be name=address,name=address, not #{inspect(piece)}"

      assert_raise RuntimeError, said, fn ->
        network(%{"OVERLAY_PUBLIC_RECORDS" => "a.example.test=192.0.2.1, #{piece}"})
      end
    end
  end

  test "the switch of the node listener is read as on by its two words, and kept as set" do
    for {word, on?} <-
          [{"true", true}, {"1", true}, {"false", false}, {"0", false}] ++
            [{"TRUE", false}, {"yes", false}, {" true", false}] do
      listener = production(%{"OVERLAY_ENABLED" => word})[:overlay]
      assert {listener[:enabled], listener[:enabled_as_set]} == {on?, word}
    end

    for unset <- [nil, ""] do
      listener = production(%{"OVERLAY_ENABLED" => unset})[:overlay]
      assert {listener[:enabled], listener[:enabled_as_set]} == {false, nil}
    end
  end

  test "the network's names have their defaults where they are unset or blank" do
    defaults = {"overlay.internal", "sixnet.internal", []}
    assert network(%{}) == defaults

    for blank <- ["", " \n"] do
      assert network(%{"OVERLAY_BASE_DOMAIN" => blank, "OVERLAY_PLATFORM_HOSTNAME" => blank}) ==
               defaults
    end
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
