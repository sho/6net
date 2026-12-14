defmodule Sixnet.Overlay.CA do
  @moduledoc """
  Sixnet's internal certificate authority for the overlay.

  Phase 1's gateway terminates TLS itself (master §0) rather than proxying to a
  public certificate, so it needs a certificate for the platform's overlay
  hostname. Nodes trust exactly this root and nothing else: it reaches them as
  `gateway.ca_pem` in their config document (master §2.5), and
  `node/internal/state`'s `RecordGateway` is what writes it down on the node.
  Nothing public ever chains to it, and nothing here is a substitute for a
  public CA — a leaf this signs is worth exactly what the config document that
  carried the root was worth.

  Built on `:public_key` and the OTP-PUB-KEY records directly. `x509` is not a
  dependency of this app and one CA is not enough certificate work to make it
  one.

  ## One root, minted on first ask

  `ensure_root/0` is the only way a root comes into being, and `root_pem/0`
  calls it. That is deliberate: the config document's `gateway.ca_pem` is
  rendered from this, a document is only re-rendered when something a node can
  see moves, and a root that appeared *after* a render would leave every
  already-rendered node pinning `null` with nothing to trigger a second one.
  Minting on the first read means the first document ever written carries the
  real root, and every one after it carries the same bytes — a root is created
  once and lives ten years, so this is idempotent in practice as well as in
  principle.

  The creation is serialised by
  `pg_advisory_xact_lock(hashtextextended('overlay:ca', 0))` inside the
  transaction that writes the row, with a partial unique index on `label`
  behind it for a writer the lock does not know about. `overlay:ca` is a
  **leaf**: nothing is locked while it is held, so it cannot be half of a
  cycle, and a caller that already holds another of this context's locks —
  `Sixnet.Overlay.RenderWorker` holds `overlay:render` — can take it
  without joining an order.

  ## What is public and what is not

  `certificate_pem` is public by construction: it is what every node is told to
  pin. The private key is Cloak-encrypted at rest, `redact: true`, and out of
  `Inspect` (`Sixnet.Overlay.CAKey`), and it is decoded into memory only
  inside this module, only to sign. Nothing here logs, and no function returns
  the root's private key — `root_pem/0` hands back the certificate alone.

  ## The shape of what it issues

  A P-256 key and `ecdsa-with-SHA256` throughout, root and leaf. The root is
  `basicConstraints{cA: true, pathLenConstraint: 0}` critical — it signs
  gateway leaves and nothing that could sign anything else —
  `keyUsage[keyCertSign, cRLSign]` critical, ten years. The leaf is Task 4's,
  is not a CA, carries `serverAuth` alone, is `keyUsage[digitalSignature]` (an
  ECDSA key encrypts nothing, so `keyEncipherment` would be a bit no handshake
  can use), and lives ninety days from issue — starting five minutes before it,
  because the gateway's clock and this app's are two clocks and a leaf from the
  future is a leaf a node refuses.
  """

  require Record

  import Ecto.Query

  alias Sixnet.Overlay.CAKey
  alias Sixnet.Repo

  # The OTP-PUB-KEY records `:public_key.pkix_sign/2` builds a certificate out
  # of. Private: nothing outside this module has any business assembling a
  # certificate, and a record leaking into a caller would make the ASN.1 shape
  # part of this context's surface.
  Record.defrecordp(
    :tbs_certificate,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :otp_certificate,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :validity,
    :Validity,
    Record.extract(:Validity, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :signature_algorithm,
    :SignatureAlgorithm,
    Record.extract(:SignatureAlgorithm, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :subject_public_key_info,
    :OTPSubjectPublicKeyInfo,
    Record.extract(:OTPSubjectPublicKeyInfo, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :public_key_algorithm,
    :PublicKeyAlgorithm,
    Record.extract(:PublicKeyAlgorithm, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :attribute_type_and_value,
    :AttributeTypeAndValue,
    Record.extract(:AttributeTypeAndValue, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :basic_constraints,
    :BasicConstraints,
    Record.extract(:BasicConstraints, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :ec_private_key,
    :ECPrivateKey,
    Record.extract(:ECPrivateKey, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :ec_point,
    :ECPoint,
    Record.extract(:ECPoint, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  @lock_key "overlay:ca"
  @root_label "root"
  @root_common_name "Sixnet Overlay Root CA"
  @root_validity_days 3650

  # prime256v1 / secp256r1, id-ecPublicKey and ecdsa-with-SHA256. Spelled as
  # OIDs because that is what the records hold; `:public_key` has no atom for
  # any of the three.
  @curve {1, 2, 840, 10045, 3, 1, 7}
  @ec_public_key {1, 2, 840, 10045, 2, 1}
  @ecdsa_with_sha256 {1, 2, 840, 10045, 4, 3, 2}

  # RFC 5280 §4.2.1 extension identifiers, and §4.1.2.4's common name.
  @id_at_common_name {2, 5, 4, 3}
  @id_ce_subject_key_identifier {2, 5, 29, 14}
  @id_ce_key_usage {2, 5, 29, 15}
  @id_ce_subject_alt_name {2, 5, 29, 17}
  @id_ce_basic_constraints {2, 5, 29, 19}
  @id_ce_authority_key_identifier {2, 5, 29, 35}
  @id_ce_ext_key_usage {2, 5, 29, 37}

  # id-kp-serverAuth, and nothing else. A leaf that could also authenticate a
  # client is a leaf that could be presented back at us.
  @id_kp_server_auth {1, 3, 6, 1, 5, 5, 7, 3, 1}

  @gateway_validity_days 90

  # Five minutes of backdating on a leaf's `notBefore`. The gateway is a
  # separate container with its own clock, and so is every node that verifies
  # what it presents: a leaf stamped "valid from now" is a leaf anything a few
  # seconds behind us refuses outright, on the one path — a boot, a renewal —
  # where there is no older certificate to fall back to. The same reason
  # `Sixnet.Overlay.InternalToken`'s window is symmetric. It buys nothing an
  # attacker wants: the life is measured from issue, so this is five minutes
  # of tolerance rather than five minutes of extra validity.
  @clock_skew_seconds 300

  @doc """
  The overlay's root, creating it the first time it is asked for.

  Idempotent: the second call reads the row the first one wrote. Concurrent
  calls serialise on `overlay:ca` and the loser reads rather than writes, so
  there is exactly one live root however many callers arrive at once.

  **The read comes first, outside the transaction and outside the lock.** A
  root is minted once and lives ten years, so every call after the first is a
  read of a row that is already there, and every one of those taking a
  transaction and an advisory lock would put a serialisation point on the
  renderer's path — `Sixnet.Overlay.RenderWorker` asks for this on every
  render — to protect an event that has already happened. Missing is the only
  answer worth locking for, and the lock is taken then, with the read repeated
  under it.

  The struct carries the encrypted key. Nothing outside this module should hold
  one; `root_pem/0` is what a caller that wants the certificate asks for.
  """
  @spec ensure_root() :: {:ok, CAKey.t()} | {:error, term()}
  def ensure_root do
    case live_root() do
      %CAKey{} = root -> {:ok, root}
      nil -> mint_root_once()
    end
  end

  @doc """
  The root certificate, PEM-encoded — and never anything else.

  This is the value that reaches a node as `gateway.ca_pem`, so it is the
  certificate alone: a caller of this function is publishing what it gets back.

  It mints the root if there is none, for the reason in the moduledoc — a
  document rendered before the root existed would pin `null` forever. A failure
  here is a broken installation rather than a condition to branch on, so it
  raises.
  """
  @spec root_pem() :: String.t()
  def root_pem do
    case ensure_root() do
      {:ok, %CAKey{certificate_pem: certificate_pem}} ->
        certificate_pem

      {:error, reason} ->
        raise "overlay CA: could not read or mint the root certificate: #{inspect(reason)}"
    end
  end

  @typedoc """
  A freshly issued leaf, and the only place its private key ever exists.

  `ca_pem` rides along so the caller can install a chain without a second
  request, and is the same bytes `root_pem/0` answers.
  """
  @type leaf :: %{
          certificate_pem: String.t(),
          private_key_pem: String.t(),
          ca_pem: String.t(),
          serial: pos_integer(),
          not_before: DateTime.t(),
          not_after: DateTime.t()
        }

  @doc """
  A ninety-day server certificate for the gateway, signed by the root.

  `hostname` is the name nodes dial the mothership by and the one they verify —
  the `dNSName` SAN. `addresses` are the gateway's overlay addresses, one per
  organization it holds a grant in, and become `iPAddress` SANs: nothing
  verifies against those in the ordinary path, but an operator connecting to a
  literal address should not be told the certificate is wrong.

  A **fresh key every time**, returned to the caller and stored nowhere.
  Renewal is therefore just another call: the gateway asks again at two thirds
  of the leaf's life and swaps it in without a listener restart, and this app
  keeps no record it would have to expire. The root row stays the only key
  material this context holds.

  Ninety days rather than a year because the renewal path is the only thing
  that proves the issuing path still works. A certificate nobody has replaced
  is a certificate nobody has tested replacing.

  Raises on an address that is not a well-formed IPv6 literal. Whether an
  address is one the *caller* may name is a different question and is
  `Sixnet.Overlay.issue_gateway_cert/1`'s, at the door.
  """
  @spec issue_gateway_cert(keyword()) :: {:ok, leaf()} | {:error, term()}
  def issue_gateway_cert(opts) do
    hostname = Keyword.fetch!(opts, :hostname)
    addresses = Keyword.fetch!(opts, :addresses)

    with {:ok, root} <- ensure_root() do
      {:ok, sign_gateway_cert(root, hostname, addresses)}
    end
  end

  defp sign_gateway_cert(%CAKey{} = root, hostname, addresses) do
    issuer_key = decode_private_key(root.encrypted_private_key)
    key = generate_key()
    serial = serial()
    issued_at = DateTime.utc_now() |> DateTime.truncate(:second)
    not_before = DateTime.add(issued_at, -@clock_skew_seconds, :second)
    not_after = DateTime.add(issued_at, @gateway_validity_days, :day)

    tbs =
      tbs_certificate(
        version: :v3,
        serialNumber: serial,
        signature: signature_algorithm(algorithm: @ecdsa_with_sha256),
        # The root's subject as it was ISSUED, read back off the certificate
        # rather than recomposed from `@root_common_name`. A chain is built by
        # matching this field to the issuer's subject byte for byte, and a
        # rotation that changed the name would otherwise sign leaves nothing
        # could build a path for.
        issuer: subject_of(root.certificate_pem),
        validity: validity(notBefore: asn1_time(not_before), notAfter: asn1_time(not_after)),
        subject: common_name(hostname),
        subjectPublicKeyInfo: public_key_info(key),
        extensions: [
          extension(
            extnID: @id_ce_basic_constraints,
            critical: true,
            extnValue: basic_constraints(cA: false)
          ),
          # `digitalSignature` alone. The key is ECDSA, so nothing ever
          # encrypts to it — every cipher suite a P-256 leaf can serve does
          # ECDHE and signs the exchange — and `keyEncipherment` would be a bit
          # asserting a use this certificate has no algorithm for.
          extension(
            extnID: @id_ce_key_usage,
            critical: true,
            extnValue: [:digitalSignature]
          ),
          extension(
            extnID: @id_ce_ext_key_usage,
            critical: false,
            extnValue: [@id_kp_server_auth]
          ),
          extension(
            extnID: @id_ce_subject_alt_name,
            critical: false,
            extnValue: subject_alt_names(hostname, addresses)
          ),
          extension(
            extnID: @id_ce_subject_key_identifier,
            critical: false,
            extnValue: key_identifier(key)
          ),
          # Recomputed from the issuer's key rather than copied out of its
          # certificate: both are SHA-1 over the same public point, so they
          # cannot disagree, and reading it back would mean handling a root
          # that somehow carries no subjectKeyIdentifier.
          extension(
            extnID: @id_ce_authority_key_identifier,
            critical: false,
            extnValue:
              {:AuthorityKeyIdentifier, key_identifier(issuer_key), :asn1_NOVALUE, :asn1_NOVALUE}
          )
        ]
      )

    %{
      certificate_pem: certificate_pem(:public_key.pkix_sign(tbs, issuer_key)),
      private_key_pem: private_key_pem(key),
      ca_pem: root.certificate_pem,
      serial: serial,
      not_before: not_before,
      not_after: not_after
    }
  end

  defp subject_alt_names(hostname, addresses) do
    [{:dNSName, String.to_charlist(hostname)} | Enum.map(addresses, &{:iPAddress, octets(&1)})]
  end

  # The sixteen octets of an IPv6 literal. `parse_ipv6strict_address` and not
  # `parse_address`: an overlay address is always IPv6, and the v4 spelling of
  # one would be a second name for the same thing — the same reason
  # `Sixnet.Overlay.Ingress` parses strictly.
  defp octets(address) do
    {:ok, tuple} = address |> String.to_charlist() |> :inet.parse_ipv6strict_address()

    for hextet <- Tuple.to_list(tuple), into: <<>>, do: <<hextet::16>>
  end

  defp subject_of(certificate_pem) do
    certificate = :public_key.pkix_decode_cert(der(certificate_pem), :otp)

    tbs_certificate(otp_certificate(certificate, :tbsCertificate), :subject)
  end

  # ── Storage ───────────────────────────────────────────────────────────────

  defp lock do
    Ecto.Adapters.SQL.query!(
      Repo,
      "SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))",
      [@lock_key]
    )

    :ok
  end

  defp mint_root_once do
    Repo.transact(fn ->
      :ok = lock()

      # Read again, under the lock. The read in `ensure_root/0` raced every
      # other caller by design; the loser of that race has to find the winner's
      # row here rather than write a second one, and the partial unique index
      # on `label` is what catches a writer that took no lock at all.
      case live_root() do
        %CAKey{} = root -> {:ok, root}
        nil -> mint_root()
      end
    end)
  end

  defp live_root do
    root =
      Repo.one(
        from(key in CAKey,
          where: key.label == ^@root_label and is_nil(key.retired_at)
        )
      )

    refuse_expired(root)
  end

  # A root past its `not_after` is not a root, and this refuses rather than
  # falls back: minting a second one would collide with the partial unique
  # index, and quietly serving the expired one would sign leaves that every
  # node rejects while telling the gateway its renewal succeeded. Rotation is
  # what fixes this and rotation is not implemented (`Sixnet.Overlay.CAKey`
  # — nothing writes `retired_at`), so the honest answer is a loud stop.
  #
  # The message carries dates and no key material: an exception is a crash
  # report, a log line and a Sentry event.
  defp refuse_expired(nil), do: nil

  defp refuse_expired(%CAKey{} = root) do
    if DateTime.after?(DateTime.utc_now(), root.not_after) do
      raise "overlay CA: the live root expired at #{DateTime.to_iso8601(root.not_after)} " <>
              "and nothing may be issued under it. Rotation — a second row, the first " <>
              "retired, and an overlay change so every node re-renders and re-pins — is " <>
              "not implemented."
    else
      root
    end
  end

  defp mint_root do
    key = generate_key()
    issued_at = DateTime.utc_now() |> DateTime.truncate(:second)
    # Validators check the root's dates too: backdating only the leaf still
    # rejects a newly enrolled node whose clock is behind the issuer's.
    not_before = DateTime.add(issued_at, -@clock_skew_seconds, :second)
    not_after = DateTime.add(issued_at, @root_validity_days, :day)

    tbs =
      tbs_certificate(
        version: :v3,
        serialNumber: serial(),
        signature: signature_algorithm(algorithm: @ecdsa_with_sha256),
        issuer: common_name(@root_common_name),
        validity: validity(notBefore: asn1_time(not_before), notAfter: asn1_time(not_after)),
        subject: common_name(@root_common_name),
        subjectPublicKeyInfo: public_key_info(key),
        extensions: [
          # `pathLenConstraint: 0`: this root signs end-entity certificates and
          # nothing that could sign another. There is one issuer in this scheme
          # and there is no plan for a second, so saying so in the certificate
          # costs nothing and makes an intermediate minted against this root
          # unusable rather than merely unexpected.
          extension(
            extnID: @id_ce_basic_constraints,
            critical: true,
            extnValue: basic_constraints(cA: true, pathLenConstraint: 0)
          ),
          extension(
            extnID: @id_ce_key_usage,
            critical: true,
            extnValue: [:keyCertSign, :cRLSign]
          ),
          extension(
            extnID: @id_ce_subject_key_identifier,
            critical: false,
            extnValue: key_identifier(key)
          )
        ]
      )

    %CAKey{}
    |> CAKey.changeset(%{
      label: @root_label,
      certificate_pem: certificate_pem(:public_key.pkix_sign(tbs, key)),
      encrypted_private_key: private_key_pem(key),
      not_before: not_before,
      not_after: not_after
    })
    |> Repo.insert()
  end

  # ── Certificate parts ─────────────────────────────────────────────────────

  # A fresh P-256 key. `:public_key.generate_key/1` answers an `ECPrivateKey`
  # record carrying both halves, which is what `pkix_sign/2` signs with and
  # what `public_key_info/1` reads the point out of.
  defp generate_key, do: :public_key.generate_key({:namedCurve, @curve})

  # 127 bits of entropy, sign bit cleared. A serial is a positive INTEGER
  # (RFC 5280 §4.1.2.2) and clearing the top bit is what keeps DER from padding
  # it out to a seventeenth octet.
  defp serial do
    <<_sign::1, serial::127>> = :crypto.strong_rand_bytes(16)
    serial
  end

  defp common_name(name) do
    {:rdnSequence,
     [[attribute_type_and_value(type: @id_at_common_name, value: {:utf8String, name})]]}
  end

  defp public_key_info(key) do
    ec_private_key(publicKey: point) = key

    subject_public_key_info(
      algorithm:
        public_key_algorithm(algorithm: @ec_public_key, parameters: {:namedCurve, @curve}),
      subjectPublicKey: ec_point(point: point)
    )
  end

  # RFC 5280 §4.2.1.2 method (1): SHA-1 over the public key bit string. SHA-1
  # is the specified construction and is not a signature — it names a key, it
  # does not vouch for one.
  defp key_identifier(key) do
    ec_private_key(publicKey: point) = key

    :crypto.hash(:sha, point)
  end

  # RFC 5280 §4.1.2.5: UTCTime through 2049, GeneralizedTime from 2050. The
  # cliff is real rather than theoretical — a UTCTime `50…` reads as 1950 — and
  # a root minted in 2040 for ten years lands the far side of it.
  defp asn1_time(%DateTime{year: year} = at) when year < 2050,
    do: {:utcTime, at |> Calendar.strftime("%y%m%d%H%M%SZ") |> String.to_charlist()}

  defp asn1_time(%DateTime{} = at),
    do: {:generalTime, at |> Calendar.strftime("%Y%m%d%H%M%SZ") |> String.to_charlist()}

  defp certificate_pem(der), do: :public_key.pem_encode([{:Certificate, der, :not_encrypted}])

  defp der(certificate_pem) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(certificate_pem)

    der
  end

  defp private_key_pem(key),
    do: :public_key.pem_encode([:public_key.pem_entry_encode(:ECPrivateKey, key)])

  # The one place the root's key comes back into memory, and it goes no further
  # than `pkix_sign/2`. The SEC1 PEM carries the public point too, so the record
  # this returns is the one `generate_key/0` produced, `key_identifier/1`
  # included.
  defp decode_private_key(private_key_pem) do
    [entry] = :public_key.pem_decode(private_key_pem)

    :public_key.pem_entry_decode(entry)
  end
end
