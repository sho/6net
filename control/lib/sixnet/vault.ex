defmodule Sixnet.Vault do
  @moduledoc """
  Encrypts the secrets 6net stores: the CA's private key and enrolment
  material.

  The key is 32 bytes, base64-encoded, in `SIXNET_ENCRYPTION_KEY`. Development
  and tests use a fixed key from their config files. AES-256-GCM, so a stored
  value that has been altered fails to decrypt rather than decrypting to
  something else.
  """

  use Cloak.Vault, otp_app: :sixnet

  @impl GenServer
  def init(config) do
    key =
      System.get_env("SIXNET_ENCRYPTION_KEY") || Keyword.get(config, :key) ||
        raise "SIXNET_ENCRYPTION_KEY is required but not set"

    {:ok,
     Keyword.put(config, :ciphers,
       default: {Cloak.Ciphers.AES.GCM, tag: "AES.GCM.V1", key: Base.decode64!(key)}
     )}
  end
end
