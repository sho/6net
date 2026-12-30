defmodule SixnetWeb.Api.TimesTest do
  @moduledoc """
  A time from a client is an RFC 3339 one that the database can take, and
  where it is stored, one whose year in UTC has four digits. Any other is 422
  `invalid`.
  """

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo

  # The database's first instant and the last a stored time may be, each with
  # what is just past it.
  @first "-4713-11-24T00:00:00Z"
  @before_the_first ["-4713-11-23T23:59:59.999999Z", "-9999-01-01T00:00:00Z"]
  @last "9999-12-31T23:59:59Z"
  @after_the_last ["9999-12-31T23:59:59-00:01", "9999-12-31T23:59:59-23:59"]

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    [from, to] = for _ <- 1..2, do: machine_node!(credential, network)
    person = member!(credential, network)
    %{credential: credential, network: network, from: from, to: to, person: person}
  end

  defp ask(ctx, verb, path, status, body \\ %{}),
    do: call!(ctx.credential, verb, path, status, body, acting(ctx.person))

  test "a timeline is read before one", ctx do
    read = fn at, status ->
      query = URI.encode_query(before: at)
      ask(ctx, :get, "/networks/#{ctx.network}/timeline?#{query}", status)
    end

    for at <- @before_the_first, do: assert(read.(at, 422) == %{"error" => "invalid"})
    assert %{"events" => []} = read.(@first, 200)
    # Nothing is stored, and what is past the last is after everything.
    for at <- [@last | @after_the_last], do: assert(%{"events" => [_ | _]} = read.(at, 200))
  end

  test "a machine's presence is asked since one, which is not the database's to take", ctx do
    machine = Repo.get!(Node, ctx.from).machine_id

    for {at, seen?} <-
          Enum.map([@first | @before_the_first], &{&1, true}) ++
            Enum.map([@last | @after_the_last], &{&1, false}) do
      path = "/networks/#{ctx.network}/subjects/#{machine}/presence?"
      assert %{"seen_since" => ^seen?} = ask(ctx, :get, path <> URI.encode_query(since: at), 200)
    end
  end

  test "a claim lapses at one", ctx do
    laptop = node!(ctx.network, %{user_id: ctx.person})
    path = "/nodes/#{laptop}/claim-expiry"

    for at <- @before_the_first ++ @after_the_last do
      assert %{"error" => "invalid"} =
               ask(ctx, :put, path, 422, %{expires_at: at, shorten: true})
    end

    assert %{"claim_expires_at" => nil} = ask(ctx, :get, "/nodes/#{laptop}", 200)

    for at <- [@last, @first] do
      ask(ctx, :put, path, 200, %{expires_at: at, shorten: true})
      assert %{"claim_expires_at" => held} = ask(ctx, :get, "/nodes/#{laptop}", 200)
      assert {:ok, held, 0} = DateTime.from_iso8601(held)
      {:ok, sent, 0} = DateTime.from_iso8601(at)
      assert DateTime.compare(held, sent) == :eq
    end
  end

  test "a path ends at one", ctx do
    service = service!(ctx.credential, ctx.network, ctx.to, 8080)
    path = "/networks/#{ctx.network}/reach"
    body = &%{node_id: ctx.from, service_id: service, expires_at: &1}

    for at <- @before_the_first ++ @after_the_last,
        do: assert(ask(ctx, :post, path, 422, body.(at)) == %{"error" => "invalid"})

    assert %{"expires_at" => "9999-12-31T23:59:59" <> _} =
             ask(ctx, :post, path, 201, body.(@last))
  end

  test "a refused connection is allowed until one", ctx do
    [from, to] =
      for node <- [ctx.from, ctx.to] do
        NodeGrant
        |> Repo.get_by!(node_id: node, organization_id: ctx.network)
        |> Repo.preload(:organization)
      end

    refusal = reach_refusal_fixture(Repo.get!(Node, ctx.to), from, to, port: 9090).id
    path = "/networks/#{ctx.network}/refusals/#{refusal}/allow"
    body = &%{kind: "api", reach: "this_machine", expires_at: &1}

    for at <- @before_the_first ++ @after_the_last,
        do: assert(ask(ctx, :post, path, 422, body.(at)) == %{"error" => "invalid"})

    ask(ctx, :post, path, 200, body.(in_an_hour()))
  end

  test "the feed's cursor is a number the database can take", ctx do
    last = 9_223_372_036_854_775_807
    ask(ctx, :get, "/events?after=#{last + 1}", 422)
    refute call(ctx.credential, :get, "/events?after=#{last}").status == 422
  end
end
