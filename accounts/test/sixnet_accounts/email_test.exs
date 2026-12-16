defmodule SixnetAccounts.EmailTest do
  use ExUnit.Case, async: true

  alias SixnetAccounts.Email

  test "case, surrounding space, letter forms and the domain's script make no difference" do
    for {given, canonical} <- [
          {"ada@example.com", "ada@example.com"},
          {"  Ada@Example.COM \n", "ada@example.com"},
          {"ada@bücher.example", "ada@xn--bcher-kva.example"},
          {"ada@XN--BCHER-KVA.example", "ada@xn--bcher-kva.example"},
          # An e and a combining accent, and the one letter.
          {"rené@example.com", "rené@example.com"},
          {"RENÉ@example.com", "rené@example.com"}
        ] do
      assert Email.canonical(given) == {:ok, canonical}
      assert Email.canonical(canonical) == {:ok, canonical}
    end
  end

  test "dots and tags are part of the address" do
    assert Email.canonical("a.b+news@example.com") == {:ok, "a.b+news@example.com"}
    assert Email.canonical("ab@example.com") == {:ok, "ab@example.com"}
  end

  test "anything that is not one address is refused" do
    for address <- [
          nil,
          %{"a" => "b"},
          "",
          "ada",
          "@example.com",
          "ada@",
          "ada@localhost",
          "ada@example",
          "ada@-example.com",
          "ada@exa_mple.com",
          "ada@example..com",
          "ada@127.0.0.1",
          "ada@[127.0.0.1]",
          "ada@example.com, bob@example.com",
          "ada@example.com bob@example.com",
          "ada@bob@example.com",
          "Ada <ada@example.com>",
          "ada@example.com\r\nBcc: bob@example.com",
          "a da@example.com",
          "ada\0@example.com",
          <<255, "@example.com">>,
          String.duplicate("a", 65) <> "@example.com",
          "ada@" <> String.duplicate(String.duplicate("a", 60) <> ".", 5) <> "com"
        ] do
      assert Email.canonical(address) == :error, inspect(address)
    end
  end
end
