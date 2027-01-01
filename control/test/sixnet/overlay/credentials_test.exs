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

  describe "confirms?/2" do
    test "is the credential it was minted from, and no other, nor what is not text" do
      {credential, hash} = Credentials.mint()
      {other, _hash} = Credentials.mint()

      assert Credentials.confirms?(credential, hash)

      # What is stored is not itself a credential.
      for presented <- [
            hash,
            other,
            credential <> "x",
            "",
            nil,
            [credential],
            %{value: credential},
            7
          ],
          do: refute(Credentials.confirms?(presented, hash))

      for presented <- [credential, nil], do: refute(Credentials.confirms?(presented, nil))
    end

    test "hashes and compares once whether or not one was issued, and not what is too long" do
      {credential, hash} = Credentials.mint()
      longest = String.duplicate("a", 512)

      assert Credentials.confirms?(longest, Credentials.hash(longest))
      refute Credentials.confirms?(longest <> "a", Credentials.hash(longest <> "a"))

      for {presented, stored, times} <- [
            {credential, hash, 1},
            {"wrong", hash, 1},
            {credential, nil, 1},
            {longest, hash, 1},
            {longest <> "a", hash, 0},
            {longest <> "a", nil, 0},
            {nil, hash, 0}
          ] do
        assert {times, times} == compared(fn -> Credentials.confirms?(presented, stored) end)
      end
    end

    # How often `fun` hashes, and how often it compares in constant time.
    defp compared(fun) do
      hash = {Credentials, :hash, 1}
      compare = {Plug.Crypto, :secure_compare, 2}
      for mfa <- [hash, compare], do: :erlang.trace_pattern(mfa, true, [:local])

      task =
        Task.async(fn ->
          receive do: (:go -> fun.())
        end)

      :erlang.trace(task.pid, true, [:call])
      send(task.pid, :go)
      Task.await(task)
      delivered = :erlang.trace_delivered(task.pid)
      assert_receive {:trace_delivered, _pid, ^delivered}
      for mfa <- [hash, compare], do: :erlang.trace_pattern(mfa, false, [:local])
      {calls(task.pid, hash), calls(task.pid, compare)}
    end

    defp calls(pid, {module, name, _arity} = mfa, count \\ 0) do
      receive do
        {:trace, ^pid, :call, {^module, ^name, _args}} -> calls(pid, mfa, count + 1)
      after
        0 -> count
      end
    end
  end
end
