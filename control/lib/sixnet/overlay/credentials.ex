defmodule Sixnet.Overlay.Credentials do
  @moduledoc """
  How the two secrets a node is handed at its exchange are shaped, and how the
  one of them Sixnet keeps is kept.

  There are exactly two, they are handed over exactly once — in the exchange
  response — and neither is ever stored in the form the node holds it in
  (master §2.8):

    * the **node credential** is a per-node bearer, presented on every later
      call over the overlay. Sixnet stores `nodes.node_credential_hash` and
      compares against that, which is why a stolen row buys nothing that a
      stolen credential would;
    * the **runtime token** is identity only — `jti`, node, enrollment, case
      runtime — and `runtime_tokens` stores the `jti` alone. Its secret half is
      deliberately unverifiable, because the token is not what authenticates:
      `Sixnet.Overlay.RuntimeToken` states the acceptance rule, and it is
      the ATTRIBUTED OVERLAY ADDRESS that has to match. Off-net a leaked token
      is inert, so a hash column here would be guarding a door that is already
      shut.

  Both are 32 bytes from `:crypto.strong_rand_bytes/1`, url-encoded without
  padding — the shape `Sixnet.Mcp.DeviceAuth` mints in, and the one that
  survives an environment variable and a JSON body unchanged.

  ## One spelling of the hash

  `POST /overlay/self/revoke` is the deliberate exception to the off-overlay
  restriction: a body node id names the identity and its credential confirms
  it. Its only effect is terminal revocation of that node, never access. A
  stolen credential can deny service to that node and cannot target another.
  Retries verify the retained hash but append no second revoked fact.

  `hash/1` is sha256, lower-case hex, and it is the only place in this context
  that says so. `Sixnet.Overlay.EnrollmentFlow.hash/1` — the nonce's hash —
  is this function under the name the enrollment reads it by. A second spelling
  is a second thing that can drift from the column it is compared against.

  `verify/2` compares HASHES with `Plug.Crypto.secure_compare/2` rather than
  the credentials themselves, exactly as `SixnetWeb.Plugs.OverlayHeadAuth`
  does and for the same reason: `secure_compare/2` refuses two binaries of
  different sizes immediately, so comparing raw secrets would leak the length
  of ours to anybody willing to time a few thousand requests.
  """

  @typedoc "A runtime token: the id that is stored, and the token that is not."
  @type runtime_token :: %{jti: String.t(), token: String.t()}

  @doc """
  Mints a node credential: `{credential, hash}`.

  The credential goes to the node and the hash goes on the row. Nothing here
  keeps either of them, and there is no door that hands the credential back —
  a node that loses it re-enrols.
  """
  @spec mint() :: {String.t(), String.t()}
  def mint do
    credential = secret()
    {credential, hash(credential)}
  end

  @doc """
  Mints a runtime token: `%{jti: jti, token: jti <> "." <> secret}`.

  The `jti` is the identity `runtime_tokens` records and the whole token is
  what the node presents, so the row a presented token names can be found
  without a scan.
  """
  @spec mint_runtime_token() :: runtime_token()
  def mint_runtime_token do
    jti = UUIDv7.generate()
    %{jti: jti, token: jti <> "." <> secret()}
  end

  @doc "A credential as it is stored: sha256, lower-case hex."
  @spec hash(String.t()) :: String.t()
  def hash(credential) when is_binary(credential),
    do: :sha256 |> :crypto.hash(credential) |> Base.encode16(case: :lower)

  @doc """
  Whether `presented` is the credential `stored` is the hash of.

  A node that has never been issued one holds `nil`, and nothing matches it —
  the row says the door was never opened, and a presented credential must not
  be able to open it.
  """
  @spec verify(String.t(), String.t() | nil) :: boolean()
  def verify(presented, stored) when is_binary(presented) and is_binary(stored),
    do: Plug.Crypto.secure_compare(hash(presented), stored)

  def verify(presented, nil) when is_binary(presented), do: false

  # What a presented credential is compared with where none is stored. Nothing
  # anybody has hashes to it.
  @dummy_hash String.duplicate("0", 64)

  # A credential is 43 characters. One longer than any could be is not hashed.
  @longest 512

  @doc """
  `verify/2` for whatever a caller sent, at one cost: one hash of at most 512
  bytes and one comparison, with a dummy where no credential was ever issued.
  What is not text, or is longer than a credential could be, is no credential
  and is neither hashed nor compared.

  It says whose the credential is and nothing else. Whether its holder may do
  anything with it is the caller's question
  (`Sixnet.Overlay.Ingress.admit_credential/2`).
  """
  @spec confirms?(term(), String.t() | nil) :: boolean()
  def confirms?(presented, stored) when is_binary(presented) and byte_size(presented) <= @longest,
    do: verify(presented, stored || @dummy_hash)

  def confirms?(_presented, _stored), do: false

  defp secret, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
