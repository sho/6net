defmodule SixnetWeb.Api.NetworkSlugTest do
  @moduledoc """
  What a new network's slug may be, and that only a new one is asked.

  A device reads the name of an organization as an id or as a slug by its
  form, never as both, so a new slug may not have the form of an id. A slug
  that is stored is not judged: the network is read, renamed, linked, closed
  and reopened as any other.
  """

  use SixnetWeb.ConnCase, async: true

  import Ecto.Query
  import ExUnit.CaptureIO, only: [capture_io: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Network
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Tenants

  defp tenant! do
    {:ok, _tenant, credential} = Tenants.create("tenant-#{System.unique_integer([:positive])}")
    credential
  end

  # An id nobody has, in lower case, as a network's id is written.
  defp id_form, do: UUIDv7.generate()

  defp put(credential, id, status, body, headers \\ %{}),
    do: call!(credential, :put, "/networks/#{id}", status, body, headers)

  # A network whose stored slug has the form of an id. Written to the table,
  # since no call makes one.
  defp stored_with_an_id_for_a_slug!(credential), do: store_slug!(credential, id_form())

  defp store_slug!(credential, slug) do
    id = network!(credential)
    {1, _} = Repo.update_all(from(n in Network, where: n.id == ^id), set: [slug: slug])
    {id, slug}
  end

  describe "a new slug of the form of an id" do
    test "is refused as invalid, by what it is, and no network is made" do
      credential = tenant!()
      id = UUIDv7.generate()

      for slug <- [
            id_form(),
            id,
            "00000000-0000-0000-0000-000000000000",
            String.duplicate("f", 8) <> "-ffff-ffff-ffff-" <> String.duplicate("f", 12)
          ] do
        assert put(credential, id, 422, %{name: "Network", slug: slug}) ==
                 %{"error" => "invalid", "fields" => %{"slug" => ["has the form of an id"]}}

        assert is_nil(Repo.get(Network, id))
        refute Repo.exists?(from(n in Network, where: n.slug == ^slug))
      end
    end

    test "is refused with a key as without, and again when the same call is sent again" do
      credential = tenant!()
      id = UUIDv7.generate()
      key = %{"idempotency-key" => "make-#{System.unique_integer([:positive])}"}
      body = %{name: "Network", slug: id_form()}
      refused = %{"error" => "invalid", "fields" => %{"slug" => ["has the form of an id"]}}

      assert put(credential, id, 422, body, key) == refused
      assert put(credential, id, 422, body, key) == refused
      assert is_nil(Repo.get(Network, id))
    end

    test "takes none of a tenant's limit" do
      {:ok, _tenant, credential} =
        Tenants.create("tenant-#{System.unique_integer([:positive])}", max_networks: 1)

      put(credential, UUIDv7.generate(), 422, %{name: "Network", slug: id_form()})
      network!(credential)
    end
  end

  test "a slug that is not one answers as it did, in the same words" do
    credential = tenant!()

    for slug <- ["Not A Slug", "-net", "net-", String.duplicate("a", 64), ""] do
      id = UUIDv7.generate()
      answer = put(credential, id, 422, %{name: "Network", slug: slug})
      assert %{"error" => "invalid", "fields" => %{"slug" => [said]}} = answer
      refute said == "has the form of an id"
      assert is_nil(Repo.get(Network, id))
    end

    # In capitals it is no slug at all, and is told so and nothing else.
    capitals = String.upcase(id_form())

    assert put(credential, UUIDv7.generate(), 422, %{name: "Network", slug: capitals}) ==
             %{"error" => "invalid", "fields" => %{"slug" => ["has invalid format"]}}
  end

  test "a slug near the form of an id is a slug" do
    credential = tenant!()
    <<head::binary-size(35), _last::binary-size(1)>> = one = id_form()

    near = [
      # A character short, and one over, after it and before it.
      head,
      one <> "0",
      "0" <> one,
      # A letter past f.
      head <> "g",
      # A hyphen one place off, either way.
      shift_hyphen(id_form(), 8, 7),
      shift_hyphen(id_form(), 8, 9),
      # No hyphens, and one group fewer.
      String.replace(id_form(), "-", ""),
      id_form() |> String.split("-") |> Enum.drop(1) |> Enum.join("-")
    ]

    for slug <- near do
      id = UUIDv7.generate()
      assert %{"slug" => ^slug} = put(credential, id, 201, %{name: "Network", slug: slug})
    end
  end

  describe "a network whose stored slug has the form of an id" do
    test "is answered as before by a call that repeats it, with its name or a new one" do
      credential = tenant!()
      {id, slug} = stored_with_an_id_for_a_slug!(credential)

      assert %{"slug" => ^slug, "name" => "Network"} =
               put(credential, id, 200, %{name: "Network", slug: slug})

      assert %{"slug" => ^slug, "name" => "Renamed"} =
               put(credential, id, 200, %{name: "Renamed", slug: slug})

      assert %{"slug" => ^slug, "name" => "Again"} = put(credential, id, 200, %{name: "Again"})
      assert %{"slug" => ^slug} = call!(credential, :get, "/networks/#{id}", 200)
      assert Repo.get!(Network, id).slug == slug
    end

    test "keeps its slug: another is refused as fixed, of the form of an id or not" do
      credential = tenant!()
      {id, slug} = stored_with_an_id_for_a_slug!(credential)

      for other <- [id_form(), "net-#{System.unique_integer([:positive])}"] do
        assert put(credential, id, 409, %{name: "Network", slug: other}) ==
                 %{"error" => "slug_fixed"}
      end

      assert Repo.get!(Network, id).slug == slug
    end

    test "is linked by its slug, both as the consumer and as the provider" do
      credential = tenant!()
      {id, slug} = stored_with_an_id_for_a_slug!(credential)
      other = network!(credential)

      for {provider, consumer, asked} <- [
            {other, id, slug},
            {id, other, Repo.get!(Network, other).slug}
          ] do
        offer =
          call!(credential, :post, "/networks/#{provider}/links", 201, %{consumer_slug: asked})

        assert %{"consumer" => %{"id" => ^consumer}, "provider" => %{"id" => ^provider}} =
                 offer["link"]

        assert %{"status" => "active"} =
                 call!(credential, :post, "/networks/#{consumer}/links/accept", 200, %{
                   token: offer["token"]
                 })
      end
    end

    test "is closed and reopened, and keeps its slug" do
      credential = tenant!()
      {id, slug} = stored_with_an_id_for_a_slug!(credential)

      assert %{"slug" => ^slug, "closed_at" => closed} =
               call!(credential, :put, "/networks/#{id}/closure", 200)

      assert closed

      assert %{"slug" => ^slug, "closed_at" => nil} =
               call!(credential, :delete, "/networks/#{id}/closure", 200)
    end

    test "is in the way of a new network that asks for its slug only as a slug of that form" do
      credential = tenant!()
      {_id, slug} = stored_with_an_id_for_a_slug!(credential)

      assert put(credential, UUIDv7.generate(), 422, %{name: "Network", slug: slug}) ==
               %{"error" => "invalid", "fields" => %{"slug" => ["has the form of an id"]}}
    end
  end

  describe "the report of slugs of the form of an id" do
    defp report, do: capture_io(fn -> Release.slugs_of_id_form_report() end)

    defp tenant_of(network), do: Repo.get!(Network, network).tenant_id

    test "is one line where there is none" do
      network!(tenant!())
      assert report() == "0 networks of 0 tenants have a slug of the form of an id\n"
    end

    test "counts and names them for each tenant, closed ones too, and writes nothing" do
      [one, two] = [tenant!(), tenant!()]
      for credential <- [one, two], do: network!(credential)

      held = for _ <- 1..2, do: stored_with_an_id_for_a_slug!(one)
      [{first, first_slug}, {second, second_slug}] = Enum.sort_by(held, &elem(&1, 1))
      {other, other_slug} = stored_with_an_id_for_a_slug!(two)
      call!(one, :put, "/networks/#{second}/closure", 200)

      written = fn ->
        {Repo.all(from(n in Network, order_by: n.id)), Repo.aggregate(Oban.Job, :count)}
      end

      before = written.()

      ones = """
      tenant #{tenant_of(first)}: 2 networks
        network #{first} (#{first_slug})
        network #{second} (#{second_slug}), closed
      """

      twos = """
      tenant #{tenant_of(other)}: 1 networks
        network #{other} (#{other_slug})
      """

      in_order = if tenant_of(first) < tenant_of(other), do: ones <> twos, else: twos <> ones

      assert report() ==
               in_order <> "3 networks of 2 tenants have a slug of the form of an id\n"

      assert written.() == before
    end

    test "lists a stored slug where a new one is refused, and no other" do
      credential = tenant!()
      <<head::binary-size(35), _last::binary-size(1)>> = one = id_form()
      near = [head, one <> "0", "0" <> one, head <> "g", String.replace(one, "-", "")]

      for slug <- [one, String.duplicate("0", 8) <> "-0000-0000-0000-000000000000" | near] do
        body = %{name: "Network", slug: slug}
        refused? = call(credential, :put, "/networks/#{UUIDv7.generate()}", body).status == 422

        # One that is made is stored already.
        if refused?, do: store_slug!(credential, slug)
        assert String.contains?(report(), "(#{slug})") == refused?, slug
        assert refused? == slug not in near, slug
      end
    end
  end

  describe "a stored slug that is not one DNS label" do
    defp not_labels do
      one = "net-#{System.unique_integer([:positive])}"
      ["", ".", "#{one}.b", ".#{one}", "#{one}.", String.pad_trailing(one, 64, "a")]
    end

    # 63 bytes and 64 in fewer characters, and what a new slug may not have and
    # a label may.
    defp labels do
      one = "net-#{System.unique_integer([:positive])}"

      [
        one,
        String.upcase(one),
        "#{one}-",
        "#{one} b",
        "#{one}_b",
        String.pad_trailing(one, 63, "a"),
        String.pad_trailing(one <> "b", 61, "a") <> "é"
      ]
    end

    defp of_64_bytes_in_63, do: String.pad_trailing("b", 62, "a") <> "é"

    test "is told by the rule and by its statement alike" do
      credential = tenant!()

      for {slugs, one?} <- [{[of_64_bytes_in_63() | not_labels()], false}, {labels(), true}],
          slug <- slugs do
        {id, slug} = store_slug!(credential, slug)
        assert Network.one_label?(slug) == one?, inspect(slug)

        assert Repo.exists?(from(n in Network.slug_not_one_label(), where: n.id == ^id)) ==
                 not one?,
               inspect(slug)
      end
    end

    test "is none that a new network may have" do
      credential = tenant!()

      for slug <- not_labels(),
          do: put(credential, UUIDv7.generate(), 422, %{name: "Network", slug: slug})
    end

    test "is said by the network's health, and by no other network's" do
      Req.Test.stub(Sixnet.Overlay.Head.Client, &Req.Test.json(&1, %{"status" => "ok"}))
      credential = tenant!()
      {id, _slug} = store_slug!(credential, "a.#{System.unique_integer([:positive])}")
      health = &call!(credential, :get, "/networks/#{&1}/health", 200)["slug"]

      assert health.(id) == %{"status" => "not_one_label"}
      assert health.(network!(credential)) == %{"status" => "ok"}
    end

    test "leaves the network read, renamed, closed and reopened as any other" do
      credential = tenant!()
      {id, slug} = store_slug!(credential, "a.#{System.unique_integer([:positive])}")

      assert %{"slug" => ^slug} = call!(credential, :get, "/networks/#{id}", 200)

      assert %{"slug" => ^slug, "name" => "Renamed"} =
               put(credential, id, 200, %{name: "Renamed", slug: slug})

      assert %{"closed_at" => at} = call!(credential, :put, "/networks/#{id}/closure", 200)
      assert at
      assert %{"closed_at" => nil} = call!(credential, :delete, "/networks/#{id}/closure", 200)
      assert Repo.get!(Network, id).slug == slug
    end

    test "is listed by the report, by the network's id alone, and nothing is written" do
      credential = tenant!()
      network!(credential)
      report = fn -> capture_io(fn -> Release.slugs_not_one_label_report() end) end
      said = "have a slug that is not one DNS label\n"
      assert report.() == "0 networks of 0 tenants " <> said

      held = for _ <- 1..2, do: store_slug!(credential, "a.#{System.unique_integer([:positive])}")
      [first, second] = held |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      call!(credential, :put, "/networks/#{second}/closure", 200)
      written = fn -> {Repo.all(from(n in Network, order_by: n.id)), jobs()} end
      before = written.()

      assert report.() ==
               """
               tenant #{tenant_of(first)}: 2 networks
                 network #{first}
                 network #{second}, closed
               2 networks of 1 tenants #{said}\
               """

      assert written.() == before
    end

    test "is listed by the README's statement as by the report" do
      credential = tenant!()
      for slug <- not_labels() ++ labels(), do: store_slug!(credential, slug)
      readme = File.read!(Path.expand("../../../README.md", __DIR__))
      [statement] = Regex.run(~r/SELECT id, closed_at IS NOT NULL AS closed[^;]+;/, readme)

      listed = for [id, false] <- Repo.query!(statement).rows, do: Ecto.UUID.load!(id)

      assert Enum.sort(listed) ==
               Enum.map(Network.with_slugs_not_one_label(), & &1.id) |> Enum.sort()

      assert length(listed) == length(not_labels())
    end
  end

  defp jobs, do: Repo.aggregate(Oban.Job, :count)

  # The hyphen at `from` moved to `to`, the length kept.
  defp shift_hyphen(text, from, to) do
    letters = text |> String.graphemes() |> List.delete_at(from)
    letters |> List.insert_at(to, "-") |> Enum.join()
  end
end
