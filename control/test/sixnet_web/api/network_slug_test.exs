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
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Network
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
  defp stored_with_an_id_for_a_slug!(credential) do
    id = network!(credential)
    slug = id_form()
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

  # The hyphen at `from` moved to `to`, the length kept.
  defp shift_hyphen(text, from, to) do
    letters = text |> String.graphemes() |> List.delete_at(from)
    letters |> List.insert_at(to, "-") |> Enum.join()
  end
end
