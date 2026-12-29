defmodule SixnetAccounts.Orgs.SlugTest do
  use ExUnit.Case, async: true

  alias SixnetAccounts.Orgs.Slug

  defp name_part(name), do: name |> Slug.new() |> String.slice(0..-7//1)

  test "a name is folded to what a DNS name holds" do
    for {name, part} <- [
          {"Acme", "acme"},
          {"Acme  Corp -- EU", "acme-corp-eu"},
          {"Café Zoë", "cafe-zoe"},
          {"ada.lovelace+6net", "adalovelace6net"},
          {"-x-", "x"},
          {"東京", "org"},
          {"", "org"},
          {"\n", "org"}
        ] do
      assert name_part(name) == part
    end
  end

  test "every slug is one the control API accepts, however long the name" do
    for name <- [
          String.duplicate("a", 500),
          String.duplicate("ab ", 100),
          String.duplicate("a", 56) <> " b",
          "é",
          "😀"
        ],
        _again <- 1..50 do
      slug = Slug.new(name)
      assert byte_size(slug) <= 63
      assert slug =~ ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/
    end

    assert byte_size(Slug.new(String.duplicate("a", 500))) == 63
  end

  test "a slug of the form of an id is not one the control API accepts, and none is made" do
    id = "0195c0de-aaaa-7000-8000-00000000000a"
    refute Slug.valid?(id)
    refute Slug.valid?("00000000-0000-0000-0000-000000000000")

    # Near it, and a slug.
    assert Slug.valid?(String.slice(id, 0, 35))
    assert Slug.valid?(id <> "0")
    assert Slug.valid?("0" <> id)
    assert Slug.valid?(String.slice(id, 0, 35) <> "g")
    assert Slug.valid?(String.replace(id, "-", ""))
    assert Slug.valid?("acme-k7q2x")
    refute Slug.valid?(String.upcase(id))

    # A name that is an id, or most of one, is folded to a slug that is not.
    for name <- [id, String.slice(id, 0, 23), "0195c0de-aaaa-7000-8000"], _again <- 1..50 do
      assert Slug.valid?(Slug.new(name))
    end
  end

  test "two of the same name differ" do
    assert Slug.new("Acme") != Slug.new("Acme")
    assert Slug.new("Acme") =~ ~r/\Aacme-[a-z2-9]{5}\z/
  end
end
