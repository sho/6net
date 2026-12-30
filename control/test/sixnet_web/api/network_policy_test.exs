defmodule SixnetWeb.Api.NetworkPolicyTest do
  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Renders
  alias Sixnet.Repo

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)

    ada_id = UUIDv7.generate()
    bob_id = UUIDv7.generate()

    call!(credential, :put, "/people/#{ada_id}", 200, %{label: "ada", handle: "ada@example.com"})
    call!(credential, :put, "/people/#{bob_id}", 200, %{label: "bob", handle: "bob@example.com"})
    call!(credential, :put, "/networks/#{network}/members/#{ada_id}", 200)
    call!(credential, :put, "/networks/#{network}/members/#{bob_id}", 200)

    gateway_fixture(Actor.new(:user, id: ada_id, network_id: network, role: :manage))

    ada_node = node!(network, %{user_id: ada_id})
    bob_node = node!(network, %{user_id: bob_id})

    # Initial renders settle to v1
    assert :ok = perform_job(RenderWorker, %{node_id: ada_node})
    assert :ok = perform_job(RenderWorker, %{node_id: bob_node})

    %{
      credential: credential,
      network: network,
      ada_id: ada_id,
      bob_id: bob_id,
      ada_node: ada_node,
      bob_node: bob_node
    }
  end

  test "a save and a clear are each an event of the network's, and a refused save is none", ctx do
    %{credential: cred, network: net} = ctx
    path = "/networks/#{net}/policy"

    events = fn change ->
      %{"cursor" => cursor} = call!(cred, :get, "/events?limit=500", 200)
      change.()
      %{"events" => events} = call!(cred, :get, "/events?limit=500&after=#{cursor}", 200)
      for event <- events, do: {event["network_id"], event["resource"], event["record_id"]}
    end

    saved = {net, "policy", nil}
    assert events.(fn -> call!(cred, :put, path, 200, %{policy: ~s({"acls": []})}) end) == [saved]
    assert events.(fn -> call!(cred, :put, path, 422, %{policy: ~s({"acls": 1})}) end) == []
    assert events.(fn -> call!(cred, :delete, path, 200) end) == [saved]
  end

  test "GET/validate/PUT/DELETE policy, renders World v2, updates check/map/timeline, and respects ETag",
       ctx do
    %{credential: cred, network: net, ada_node: ada_node, bob_node: bob_node} = ctx

    # Initially empty
    empty = call!(cred, :get, "/networks/#{net}/policy", 200)
    assert empty["policy"] == nil
    assert empty["revision"] == 0
    assert empty["etag"] == "empty"

    # Before policy: ada cannot reach bob on 8080
    denied =
      call!(cred, :get, "/networks/#{net}/check?from=#{ada_node}&to=#{bob_node}&port=8080", 200)

    assert denied["allowed"] == false

    bob_grant =
      NodeGrant
      |> Repo.get_by!(node_id: bob_node, organization_id: net)
      |> Repo.preload(:organization)

    bob_addr = Render.address(bob_grant)

    raw_policy = """
    {
      // Engineering access to Bob's server
      "groups": {
        "group:eng": ["ada@example.com"],
      },
      "hosts": {
        "bob-box": "#{bob_addr}",
      },
      "acls": [
        {
          "action": "accept",
          "proto": "tcp",
          "src": ["group:eng"],
          "dst": ["bob-box:8000-8100"],
        },
      ],
      "tests": [
        {
          "src": "ada@example.com",
          "proto": "tcp",
          "accept": ["bob-box:8080"],
          "deny": ["bob-box:22"],
        },
      ],
    }
    """

    # Validate dry-run succeeds without persisting
    val = call!(cred, :post, "/networks/#{net}/policy/validate", 200, %{policy: raw_policy})
    assert val["valid"] == true
    assert val["tests_passed"] == 1
    assert val["compiled_rules"] == 1
    assert call!(cred, :get, "/networks/#{net}/policy", 200)["policy"] == nil

    # Failing inline test rejects PUT with 422 diagnostics
    bad_policy =
      String.replace(raw_policy, ~s("accept": ["bob-box:8080"]), ~s("accept": ["bob-box:22"]))

    err = call!(cred, :put, "/networks/#{net}/policy", 422, %{policy: bad_policy})
    assert err["error"] == "invalid_policy"
    assert [%{"path" => "$.tests[0].accept"}] = err["diagnostics"]

    # Wrong If-Match fails with 409
    mismatch =
      call!(cred, :put, "/networks/#{net}/policy", 409, %{policy: raw_policy}, %{
        "if-match" => "wrong-etag"
      })

    assert mismatch["error"] == "etag_mismatch"

    # PUT with matching If-Match succeeds
    saved =
      call!(cred, :put, "/networks/#{net}/policy", 200, %{policy: raw_policy}, %{
        "if-match" => "empty"
      })

    assert saved["revision"] == 1
    assert saved["tests_passed"] == 1
    assert saved["policy"] == raw_policy
    etag = saved["etag"]

    # Re-render both nodes and verify World v2 carries port_ranges + protos
    assert :ok = perform_job(RenderWorker, %{node_id: ada_node})
    assert :ok = perform_job(RenderWorker, %{node_id: bob_node})

    ada_world =
      call!(cred, :get, "/networks/#{net}/nodes/#{ada_node}/world", 200)["world"]["rendered"]

    assert ada_world["renderer_version"] == 2

    ada_grant =
      NodeGrant
      |> Repo.get_by!(node_id: ada_node, organization_id: net)
      |> Repo.preload(:organization)

    ada_cidr = Render.address(ada_grant) <> "/128"
    bob_cidr = bob_addr <> "/128"

    assert Enum.any?(ada_world["filters"], fn f ->
             f["src"] == ada_cidr and f["dst"] == bob_cidr and f["protos"] == [6] and
               f["port_ranges"] == [[8000, 8100]]
           end)

    # Check endpoint reflects policy + proto filtering
    allowed_tcp =
      call!(
        cred,
        :get,
        "/networks/#{net}/check?from=#{ada_node}&to=#{bob_node}&port=8080&proto=tcp",
        200
      )

    assert allowed_tcp["allowed"] == true
    assert allowed_tcp["basis"] == "acl_policy"

    denied_udp =
      call!(
        cred,
        :get,
        "/networks/#{net}/check?from=#{ada_node}&to=#{bob_node}&port=8080&proto=udp",
        200
      )

    assert denied_udp["allowed"] == false

    # Timeline includes network_policy_events
    timeline = call!(cred, :get, "/networks/#{net}/timeline", 200)["events"]

    assert Enum.any?(
             timeline,
             &(&1["ledger"] == "network_policy_events" and &1["type"] == "policy_set")
           )

    # Stale detection catches nodes after a policy clear
    cleared = call!(cred, :delete, "/networks/#{net}/policy", 200, %{}, %{"if-match" => etag})
    assert cleared["policy"] == nil
    assert cleared["revision"] == 2
    assert cleared["etag"] == "empty"

    stale = Renders.stale_node_ids(slack_seconds: 0)
    assert ada_node in stale
    assert bob_node in stale

    # After re-render, World reverts cleanly to v1 and access is denied again
    assert :ok = perform_job(RenderWorker, %{node_id: ada_node})

    ada_world_after =
      call!(cred, :get, "/networks/#{net}/nodes/#{ada_node}/world", 200)["world"]["rendered"]

    assert ada_world_after["renderer_version"] == 1

    denied_after =
      call!(cred, :get, "/networks/#{net}/check?from=#{ada_node}&to=#{bob_node}&port=8080", 200)

    assert denied_after["allowed"] == false
  end
end
