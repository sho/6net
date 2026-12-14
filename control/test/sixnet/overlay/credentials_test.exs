defmodule Sixnet.Overlay.CredentialsTest do
  @moduledoc """
  How the two secrets a node is handed are shaped, and how the one Sixnet
  keeps is kept.

  Everything here is about what does NOT come back: a hash that is not the
  credential, a comparison that does not leak a length, and a node with no
  credential that nothing matches.
  """

  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Credentials

  describe "mint/0" do
    test "is 32 random bytes, url-safe and unpadded, with only its hash to keep" do
      {credential, hash} = Credentials.mint()

      assert {:ok, raw} = Base.url_decode64(credential, padding: false)
      assert byte_size(raw) == 32

      # It rides an environment variable and a JSON body on the way to a
      # sandbox, so neither padding nor a `+` may be in it.
      refute credential =~ "="
      refute credential =~ "+"
      refute credential =~ "/"

      assert hash == Credentials.hash(credential)
      refute hash == credential
    end

    test "never mints the same credential twice" do
      {first, _} = Credentials.mint()
      {second, _} = Credentials.mint()

      refute first == second
    end
  end

  describe "mint_runtime_token/0" do
    test "carries its own id, which is the half that is stored" do
      %{jti: jti, token: token} = Credentials.mint_runtime_token()

      assert {:ok, _uuid} = Ecto.UUID.cast(jti)
      assert [^jti, secret] = String.split(token, ".")
      assert {:ok, raw} = Base.url_decode64(secret, padding: false)
      assert byte_size(raw) == 32
    end
  end

  describe "verify/2" do
    test "matches the credential it was minted from, and nothing else" do
      {credential, hash} = Credentials.mint()

      assert Credentials.verify(credential, hash)
      refute Credentials.verify(credential <> "x", hash)
      refute Credentials.verify(String.slice(credential, 0..-2//1), hash)

      {other, _hash} = Credentials.mint()
      refute Credentials.verify(other, hash)
    end

    test "a node that has never been issued one is not a node anything opens" do
      {credential, _hash} = Credentials.mint()

      refute Credentials.verify(credential, nil)
    end
  end
end
