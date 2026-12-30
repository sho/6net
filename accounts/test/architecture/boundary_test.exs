defmodule SixnetAccounts.Architecture.BoundaryTest do
  @moduledoc """
  This service is a client of the control API and nothing more. It shares no
  code, no table and no secret with the service behind it.

  Each rule is a function of a file's text, so that each can also be shown to
  catch what it is there for.
  """

  use SixnetAccounts.DataCase, async: true

  @root Path.expand("../..", __DIR__)
  @client "lib/sixnet_accounts/control/client.ex"
  @github_client "lib/sixnet_accounts/accounts/github/client.ex"
  @runtime "config/runtime.exs"

  # Everything that is compiled, run or shipped, and the tests. This file
  # names what it forbids.
  defp files do
    ["mix.exs", "Dockerfile"]
    |> Enum.concat(Path.wildcard(@root <> "/{config,lib,priv,rel,test}/**/*", match_dot: true))
    |> Enum.map(&Path.relative_to(Path.expand(&1, @root), @root))
    |> Enum.reject(
      &(File.dir?(Path.join(@root, &1)) or &1 == Path.relative_to(__ENV__.file, @root))
    )
    |> Map.new(&{&1, File.read!(Path.join(@root, &1))})
  end

  # `Sixnet.` and `SixnetWeb.`, as an alias or as an atom, and their config.
  defp names_control?(text),
    do: text =~ ~r/\bSixnet(Web)?\b(?!Accounts)/ or text =~ ~r/(?<!\w):sixnet(_web)?\b/

  defp outside_dependency?(text),
    do:
      text =~ ~r/\b(path|in_umbrella|git|github):/ or text =~ ~r/["'(\s]\.\.\/(\.\.\/)*control\b/

  defp calls_out?(text), do: text =~ ~r/(\b(Req|Finch|Mint)|:httpc|:gen_tcp)\.(?!Test)/

  defp tables_named(text) do
    for [_all, table] <-
          Regex.scan(
            ~r/(?:\bschema\s+|\bin\s+|\bfrom\(\s*|insert_all\(\s*|(?:INTO|UPDATE|FROM|JOIN)\s+)"?([a-z][a-z_]+)"?/,
            text
          ),
        do: table
  end

  defp offenders(rule, files \\ files()), do: for({path, text} <- files, rule.(text), do: path)

  # The integration test (section 5 of the design) plays the head and runs
  # the control plane's release commands, so it names both. It is not
  # compiled into the service, and runs only with its own control plane.
  @e2e "test/e2e/"
  defp service_files,
    do: Map.reject(files(), fn {path, _text} -> String.starts_with?(path, @e2e) end)

  test "the files that are checked are all there" do
    paths = Map.keys(files())
    for path <- [@client, @runtime, "mix.exs", "test/test_helper.exs"], do: assert(path in paths)
    assert length(paths) > 50
  end

  test "no file names a module or the config of the control plane" do
    assert offenders(&names_control?/1, service_files()) == []
  end

  test "a reference to the control plane would be caught" do
    for text <- [
          "Sixnet.Repo.all(query)",
          "alias Sixnet.Overlay.Network",
          "alias Sixnet, as: Control",
          "import SixnetWeb.ApiHelpers",
          ~s(:"Elixir.Sixnet.Tenants".create\(name\)),
          "Application.get_env(:sixnet, Anything)",
          "{:sixnet, path: \"../control\"}"
        ] do
      assert names_control?(text), text
    end

    for text <- [
          "SixnetAccounts.Repo.all(query)",
          "use SixnetAccountsWeb, :controller",
          ":sixnet_accounts",
          "x-sixnet-actor-id"
        ] do
      refute names_control?(text), text
    end
  end

  test "no dependency comes from outside the package registry" do
    mix = files()["mix.exs"]
    refute outside_dependency?(mix)
    for text <- files() |> Map.values(), do: refute(text =~ "../control")

    for {name, _requirement, opts} <-
          Mix.Project.config()[:deps] |> Enum.filter(&(tuple_size(&1) == 3)) do
      refute Keyword.has_key?(opts, :path), "#{name} is a path dependency"
    end

    assert outside_dependency?(~s({:sixnet, path: "../control"}))
    assert outside_dependency?(~s({:sixnet, in_umbrella: true}))
  end

  test "only the allowlisted clients make HTTP calls, and only the settings read the control API's address" do
    shipped = Map.reject(files(), fn {path, _text} -> String.starts_with?(path, "test/") end)
    assert Enum.sort(offenders(&calls_out?/1, shipped)) == Enum.sort([@client, @github_client])
    assert offenders(&(&1 =~ "CONTROL_URL" and &1 =~ "System.get_env")) == [@runtime]
    assert offenders(&(&1 =~ ~r/get_env\("CONTROL_/)) == []
    assert offenders(&(&1 =~ "GITHUB_CLIENT_" and &1 =~ "System.get_env")) == [@runtime]

    readers = offenders(&(&1 =~ ~r/\b(base_url|credential)\]|fetch!\(:(base_url|credential)\)/))
    assert readers == [@client]

    github_secret_readers =
      offenders(&(&1 =~ ~r/\bclient_secret\]|fetch!\(:client_secret\)/), shipped)

    assert github_secret_readers == [@github_client]
    refute shipped[@github_client] =~ "CONTROL_"
    refute shipped[@github_client] =~ "/api/v1"

    assert calls_out?("Req.put(url)")
    assert calls_out?(":httpc.request(url)")
  end

  # A device that signed in leaves at this service's address, so the one
  # node-facing route there is here is its own withdrawal, passed on as it
  # came (`SixnetAccountsWeb.NodeWithdrawalController`). It is named where it
  # is served, where it is sent, and where both are tested.
  @router "lib/sixnet_accounts_web/router.ex"
  @withdrawal [
    @client,
    "lib/sixnet_accounts_web/controllers/node_withdrawal_controller.ex",
    @router,
    "test/sixnet_accounts_web/node_withdrawal_test.exs"
  ]

  defp node_routes(text),
    do: Regex.scan(~r{/overlay(?:/[\w/]*)?}, text) |> List.flatten() |> Enum.uniq()

  test "the node-facing routes are never called, but for a node's own withdrawal, passed on" do
    named = offenders(&(&1 =~ "/overlay"), service_files())
    assert Enum.sort(named) == Enum.sort(@withdrawal)

    # Each names the one route whole. The router names it in two parts, the
    # scope and the route within it, so what it serves is read from what it
    # serves and not from its text.
    for path <- named -- [@router] do
      assert node_routes(files()[path]) == ["/overlay/self/revoke"], path
    end

    assert node_routes(files()[@router]) == ["/overlay/self"]

    served =
      for %{path: "/overlay" <> _rest} = route <- SixnetAccountsWeb.Router.__routes__(),
          do: {route.verb, route.path, route.plug, route.plug_opts}

    assert served == [
             {:post, "/overlay/self/revoke", SixnetAccountsWeb.NodeWithdrawalController, :revoke}
           ]

    # The one call that is sent there is the client's, and has no credential
    # of this service's in it.
    assert node_routes(files()[@client]) == ["/overlay/self/revoke"]
    assert node_routes("post \"/overlay/enroll/attach\"") == ["/overlay/enroll/attach"]

    # Only the integration test, as the head and as a device, and only the
    # routes those two have.
    played = ["/overlay/enroll", "/overlay/head", "/overlay/self"]

    for path <- offenders(&(&1 =~ "/overlay/")) -- @withdrawal do
      assert String.starts_with?(path, @e2e), path
      named = Regex.scan(~r{/overlay/\w*}, files()[path]) |> List.flatten() |> Enum.uniq()
      assert named -- played == [], path
    end
  end

  # What a person keeps out is asked for, and changed, in one place, which does
  # it for the person who is signed in (`SixnetAccounts.Cli.Absences`).
  test "what a person keeps out is asked of the control API in one file" do
    lib = Map.filter(files(), fn {path, _text} -> String.starts_with?(path, "lib/") end)
    assert offenders(&(&1 =~ ~r{/absences?\b}), lib) == ["lib/sixnet_accounts/cli/absences.ex"]
  end

  test "there is one repository, and every schema's table is one this service's migrations made" do
    assert Application.fetch_env!(:sixnet_accounts, :ecto_repos) == [SixnetAccounts.Repo]

    migrations =
      for {"priv/repo/migrations/" <> _name, text} <- files(),
          [_all, table] <- Regex.scan(~r/create table\(:(\w+)/, text),
          do: table

    {:ok, modules} = :application.get_key(:sixnet_accounts, :modules)

    schemas =
      for module <- modules,
          Code.ensure_loaded?(module),
          function_exported?(module, :__schema__, 1) do
        module.__schema__(:source)
      end

    assert length(schemas) >= 10
    assert schemas -- migrations == []

    # Tables named in text, as `from(r in "table")` and in SQL.
    named =
      for {"lib/" <> _path, text} <- files(), table <- tables_named(text), do: table

    for foreign <- ~w(networks nodes subjects tenants enrollments node_services reach_grants) do
      refute foreign in named, "#{foreign} is the control plane's table"
      refute foreign in migrations
    end

    assert "networks" in tables_named(~s|from(n in "networks")|)
    assert "nodes" in tables_named("SELECT 1 FROM nodes")
  end
end
