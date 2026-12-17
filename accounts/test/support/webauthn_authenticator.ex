defmodule SixnetAccounts.WebAuthnAuthenticator do
  @moduledoc """
  Software WebAuthn authenticator for testing ES256 (-7), EdDSA (-8),
  RS256 (-257), and tampered/malicious payloads.
  """

  defstruct [:alg, :credential_id, :public_cose, :private_key, :user_handle, :rp_id, :origin]

  @doc """
  Creates a new virtual authenticator keypair.

  `alg` may be `:es256` (default), `:eddsa`, `:rs256`, or `:es384` (unsupported).
  """
  def new(opts \\ []) do
    alg = Keyword.get(opts, :alg, :es256)
    credential_id = Keyword.get(opts, :credential_id, :crypto.strong_rand_bytes(32))
    {public_cose, private_key} = generate_keypair(alg)

    %__MODULE__{
      alg: alg,
      credential_id: credential_id,
      public_cose: public_cose,
      private_key: private_key,
      user_handle: Keyword.get(opts, :user_handle),
      rp_id: Keyword.get(opts, :rp_id, "localhost"),
      origin: Keyword.get(opts, :origin, "http://localhost")
    }
  end

  @doc "Produces registration params (`clientDataJSON`, `attestationObject`, `name`) from options."
  def register(auth, options, overrides \\ []) do
    rp_id = Keyword.get(overrides, :rp_id, options["rp"]["id"])
    origin = Keyword.get(overrides, :origin, auth.origin)
    challenge = Keyword.get(overrides, :challenge, options["challenge"])
    type = Keyword.get(overrides, :type, "webauthn.create")
    cross_origin = Keyword.get(overrides, :cross_origin, false)
    up = Keyword.get(overrides, :up, true)
    uv = Keyword.get(overrides, :uv, true)
    sign_count = Keyword.get(overrides, :sign_count, 0)
    name = Keyword.get(overrides, :name, "Test Passkey")
    user_handle = Base.url_decode64!(options["user"]["id"], padding: false)

    client_data_map =
      %{
        "type" => type,
        "challenge" => challenge,
        "origin" => origin
      }
      |> maybe_put_cross_origin(cross_origin)

    client_data_raw = Jason.encode!(client_data_map)

    cose_bin = encode_cose(auth.public_cose)
    aaguid = <<0::128>>
    cred_id = auth.credential_id
    cred_len = byte_size(cred_id)
    flags = flags_byte(up: up, uv: uv, at: true)

    auth_data =
      :crypto.hash(:sha256, rp_id) <>
        <<flags::8, sign_count::unsigned-big-integer-size(32)>> <>
        aaguid <>
        <<cred_len::unsigned-big-integer-size(16)>> <>
        cred_id <>
        cose_bin

    att_obj =
      CBOR.encode(%{
        "fmt" => "none",
        "attStmt" => %{},
        "authData" => %CBOR.Tag{tag: :bytes, value: auth_data}
      })

    params = %{
      "name" => name,
      "clientDataJSON" => Base.url_encode64(client_data_raw, padding: false),
      "attestationObject" => Base.url_encode64(att_obj, padding: false)
    }

    updated_auth = %{auth | user_handle: user_handle, rp_id: rp_id, origin: origin}
    {updated_auth, params}
  end

  @doc "Produces authentication assertion params from options."
  def authenticate(auth, options, overrides \\ []) do
    rp_id = Keyword.get(overrides, :rp_id, options["rpId"])
    origin = Keyword.get(overrides, :origin, auth.origin)
    challenge = Keyword.get(overrides, :challenge, options["challenge"])
    type = Keyword.get(overrides, :type, "webauthn.get")
    cross_origin = Keyword.get(overrides, :cross_origin, false)
    up = Keyword.get(overrides, :up, true)
    uv = Keyword.get(overrides, :uv, true)
    sign_count = Keyword.get(overrides, :sign_count, 0)
    bad_signature = Keyword.get(overrides, :bad_signature, false)
    user_handle = Keyword.get(overrides, :user_handle, auth.user_handle)
    credential_id = Keyword.get(overrides, :credential_id, auth.credential_id)

    client_data_map =
      %{
        "type" => type,
        "challenge" => challenge,
        "origin" => origin
      }
      |> maybe_put_cross_origin(cross_origin)

    client_data_raw = Jason.encode!(client_data_map)
    client_data_hash = :crypto.hash(:sha256, client_data_raw)

    flags = flags_byte(up: up, uv: uv, at: false)

    auth_data =
      :crypto.hash(:sha256, rp_id) <>
        <<flags::8, sign_count::unsigned-big-integer-size(32)>>

    signed_payload = auth_data <> client_data_hash
    signature = sign(auth.alg, auth.private_key, signed_payload)

    signature =
      if bad_signature do
        <<first, rest::binary>> = signature
        <<Bitwise.bxor(first, 0xFF), rest::binary>>
      else
        signature
      end

    %{
      "credentialId" => Base.url_encode64(credential_id, padding: false),
      "authenticatorData" => Base.url_encode64(auth_data, padding: false),
      "clientDataJSON" => Base.url_encode64(client_data_raw, padding: false),
      "signature" => Base.url_encode64(signature, padding: false),
      "userHandle" =>
        if(is_binary(user_handle),
          do: Base.url_encode64(user_handle, padding: false),
          else: ""
        )
    }
  end

  defp maybe_put_cross_origin(map, false), do: map
  defp maybe_put_cross_origin(map, value), do: Map.put(map, "crossOrigin", value)

  defp flags_byte(opts) do
    up = if Keyword.get(opts, :up, true), do: 0x01, else: 0
    uv = if Keyword.get(opts, :uv, true), do: 0x04, else: 0
    at = if Keyword.get(opts, :at, false), do: 0x40, else: 0
    up + uv + at
  end

  defp generate_keypair(:es256) do
    {pub, priv} = :crypto.generate_key(:ecdh, :secp256r1)
    <<4, x::binary-size(32), y::binary-size(32)>> = pub
    {%{1 => 2, 3 => -7, -1 => 1, -2 => x, -3 => y}, priv}
  end

  defp generate_keypair(:eddsa) do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    {%{1 => 1, 3 => -8, -1 => 6, -2 => pub}, priv}
  end

  defp generate_keypair(:rs256) do
    priv = :public_key.generate_key({:rsa, 2048, 65537})
    {:RSAPrivateKey, _, n, e, _, _, _, _, _, _, _} = priv

    {%{1 => 3, 3 => -257, -1 => :binary.encode_unsigned(n), -2 => :binary.encode_unsigned(e)},
     priv}
  end

  defp generate_keypair(:es384) do
    {pub, priv} = :crypto.generate_key(:ecdh, :secp384r1)
    <<4, x::binary-size(48), y::binary-size(48)>> = pub
    {%{1 => 2, 3 => -35, -1 => 2, -2 => x, -3 => y}, priv}
  end

  defp sign(:es256, priv, payload), do: :crypto.sign(:ecdsa, :sha256, payload, [priv, :secp256r1])
  defp sign(:eddsa, priv, payload), do: :crypto.sign(:eddsa, :none, payload, [priv, :ed25519])
  defp sign(:rs256, priv, payload), do: :public_key.sign(payload, :sha256, priv)
  defp sign(:es384, priv, payload), do: :crypto.sign(:ecdsa, :sha384, payload, [priv, :secp384r1])

  defp encode_cose(map) do
    map
    |> Map.new(fn
      {k, v} when is_binary(v) -> {k, %CBOR.Tag{tag: :bytes, value: v}}
      kv -> kv
    end)
    |> CBOR.encode()
  end
end
