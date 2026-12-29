defmodule Sixnet.Overlay.CA do
  @moduledoc """
  Sixnet's internal certificate authority for the overlay.

  Phase 1's gateway terminates TLS itself (master §0) rather than proxying to a
  public certificate, so it needs a certificate for the platform's overlay
  hostname. Nodes trust the roots this module says are live and nothing else:
  they reach a node as `gateway.ca_pem` in its config document (master §2.5),
  and `client/internal/state`'s `RecordGateway` is what writes them down on the
  node. Nothing public ever chains to one, and nothing here is a substitute for
  a public CA — a leaf this signs is worth exactly what the config document
  that carried its root was worth.

  Built on `:public_key` and the OTP-PUB-KEY records directly. `x509` is not a
  dependency of this app and one CA is not enough certificate work to make it
  one.

  ## The first root is minted on first ask

  `ensure_root/0` is the only way an installation's first root comes into
  being, and `trust_pem/0` calls it. That is deliberate: the config document's
  `gateway.ca_pem` is rendered from this, a document is only re-rendered when
  something a node can see moves, and a root that appeared *after* a render
  would leave every already-rendered node pinning `null` with nothing to
  trigger a second one. Minting on the first read means the first document
  ever written carries the real root.

  Only an empty table is minted into. Rows with none of them issuing is a
  broken installation, and a root minted behind them would be one no node has
  been told about.

  ## Two roots while one replaces the other

  A root is `staged`, `issuing`, `superseded` or `retired`
  (`Sixnet.Overlay.CAKey`). Exactly one issues, and at most two are live:

    * `stage/0` mints a second root that nodes are told to trust and nothing is
      signed with;
    * `activate/3` moves issuance to the live root it is told to, and the one
      that was issuing becomes `superseded` — still trusted, still holding its
      key, so issuance can be moved back to it;
    * `retire/1` takes the live root it is told to, which is never the one
      issuing, out of what nodes are told to trust, and erases its key.

  **A move names the root it means**, by the SHA-256 of its certificate, and
  is decided under the lock: the root is looked up, checked to be the one named
  and in the state the caller expects, and only then changed. Two operators, or
  one working from a status that has gone stale, get a refusal and not a move
  onto a root neither of them looked at.

  **What nodes trust and what signs are deliberately two things.** A node
  verifies the gateway against the roots in the document it last fetched, and
  it fetches documents through the gateway. So a root has to be in every
  node's document *before* anything is signed with it, and moving issuance is
  an act of its own that nothing here does by itself: not a render, not a
  gateway restart, not a renewal. A gateway that asks for a certificate at any
  moment is given one under a root the fleet was told about before that root
  could sign. Whether the fleet actually holds it is a question about nodes
  rather than about roots: `Sixnet.Overlay.CARotation` asks it, and
  `activate/3` runs that question under the lock, between finding the root and
  moving to it.

  `trust_pem/0` is the live roots' certificates, oldest first, one PEM after
  another. Oldest first and not issuer first, so that moving issuance changes
  no document. With one root it is that root's certificate, byte for byte.

  ## The locks

  Every write here but one is serialised by
  `pg_advisory_xact_lock(hashtextextended('overlay:ca', 0))` inside the
  transaction that makes it, with a partial unique index on `label` behind it
  for a writer the lock does not know about. `overlay:ca` is a **leaf**:
  no other lock is asked for while it is held, so it cannot be half of a
  cycle, and a caller that already holds another of this context's locks —
  `Sixnet.Overlay.RenderWorker` holds `overlay:render` — can take it
  without joining an order.

  The one is issuing, which takes no advisory lock. It stamps `last_issued_at`
  on the issuing row and signs inside that transaction, so the row is held
  until the leaf is made: an `activate/3` arriving meanwhile waits, and a leaf
  is never signed with a root that stopped issuing before the leaf existed.

  `overlay:ca:fleet` is the second lock, and is about who is in the fleet
  while issuance moves. `activate/3` takes it exclusively, ahead of
  `overlay:ca`, and holds both while it asks whether every node holds the root.
  Whatever makes a node takes it shared (`lock_fleet/1`;
  `Sixnet.Overlay.Nodes.enroll/2` does), and so does whatever changes what a
  node says it trusts (`Sixnet.Overlay.TrustReport.record/2`). So a node is
  either committed before the question is asked, and counted, or made after
  issuance has moved, and what a node says is either changed before the
  question or after the move. `Sixnet.Overlay.CARotation.accept/3` takes it
  exclusively too, alone, for the same reason: it asks what a node says and
  then writes on the answer. It
  cannot be half of a cycle either: the transaction that holds it exclusively
  waits for `overlay:ca` and for rows of this table and for nothing else, and
  nothing that holds either of those waits for a node to be made.

  ## What is public and what is not

  `certificate_pem` is public by construction: it is what every node is told to
  pin. The private key is Cloak-encrypted at rest, `redact: true`, and out of
  `Inspect` (`Sixnet.Overlay.CAKey`), and it is decoded into memory only
  inside this module, only to sign. Nothing here logs, and no function returns
  a root's private key — `trust_pem/0` hands back certificates alone, and
  `roots/0` what can be read off them.

  ## The shape of what it issues

  A P-256 key and `ecdsa-with-SHA256` throughout, root and leaf. A root is
  `basicConstraints{cA: true, pathLenConstraint: 0}` critical — it signs
  gateway leaves and nothing that could sign anything else —
  `keyUsage[keyCertSign, cRLSign]` critical, ten years. Each has its own name:
  `Sixnet Overlay Root CA` and the first eight hex digits of its key
  identifier, so the issuer a certificate names says which root signed it. A
  root minted before roots could be replaced is named `Sixnet Overlay Root CA`
  alone. The leaf is Task 4's,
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
  @fleet_lock_key "overlay:ca:fleet"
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

  @typedoc """
  What can be read off a root, and nothing that could sign with it.

  `name` is the certificate's common name, which is the issuer every leaf it
  signs carries. `key_id` is its subject key identifier in hex, forty digits.
  `fingerprint` is the SHA-256 of the certificate in lowercase hex, sixty-four
  digits: what an operator names a root by, and what a node names it by when
  it says what it trusts (`Sixnet.Overlay.TrustReport`).
  `certificate_pem` is the certificate, which is public.
  """
  @type root :: %{
          id: Ecto.UUID.t(),
          name: String.t(),
          key_id: String.t(),
          fingerprint: String.t(),
          certificate_pem: String.t(),
          state: :staged | :issuing | :superseded | :retired,
          not_before: DateTime.t(),
          not_after: DateTime.t(),
          inserted_at: DateTime.t(),
          activated_at: DateTime.t() | nil,
          last_issued_at: DateTime.t() | nil,
          retired_at: DateTime.t() | nil
        }

  @doc """
  The root that issues, creating it if this installation has none at all.

  Idempotent: the second call reads the row the first one wrote. Concurrent
  calls serialise on `overlay:ca` and the loser reads rather than writes, so
  there is exactly one root however many callers arrive at once.

  **The read comes first, outside the transaction and outside the lock.** A
  root is minted once and lives ten years, so every call after the first is a
  read of a row that is already there. Missing is the only answer worth
  locking for, and the lock is taken then, with the read repeated under it.

  `{:error, :no_issuing_root}` when there are rows and none of them issues.
  Nothing writes that state, and minting behind it would put a root no node
  has been told about in charge of the gateway's certificate.

  The struct carries the key. Nothing outside this module should hold one;
  `trust_pem/0` and `roots/0` are what a caller asks for.
  """
  @spec ensure_root() :: {:ok, CAKey.t()} | {:error, term()}
  def ensure_root do
    case issuing_root() do
      %CAKey{} = root -> {:ok, root}
      nil -> mint_root_once()
    end
  end

  @doc """
  The certificates a node is to trust, PEM-encoded — and never anything else.

  This is the value that reaches a node as `gateway.ca_pem` and a joining one
  as `gateway_ca`, so it is certificates alone: a caller of this function is
  publishing what it gets back. The live roots' certificates, oldest first; see
  "Two roots while one replaces the other". With one root it is that root's
  certificate and not a byte more.

  It mints the root if there is none, for the reason in the moduledoc — a
  document rendered before the root existed would pin `null` forever. A failure
  there is a broken installation rather than a condition to branch on, so it
  raises.

  A root past its `not_after` is still in it. The certificate says when it
  stopped being good and a node reads that for itself; leaving it out here
  would only make every render fail on the day, and a render also carries what
  a node may reach.
  """
  @spec trust_pem() :: String.t()
  def trust_pem, do: read_trust_pem() || minted_trust_pem()

  @doc """
  `trust_pem/0` for a caller that only reads: nil where there is no root yet,
  and none is minted. What a tenant is shown of a document nobody has been
  given must not be what makes the root (`Sixnet.Overlay.TenantView`).
  """
  @spec read_trust_pem() :: String.t() | nil
  def read_trust_pem do
    case live_certificates() do
      [] -> nil
      certificates -> Enum.join(certificates)
    end
  end

  defp minted_trust_pem do
    case ensure_root() do
      {:ok, %CAKey{}} ->
        Enum.join(live_certificates())

      {:error, reason} ->
        raise "overlay CA: could not read or mint the root certificate: #{inspect(reason)}"
    end
  end

  @doc """
  Every root this installation has had, oldest first, retired ones included.
  """
  @spec roots() :: [root()]
  def roots do
    from(key in views(), order_by: [key.inserted_at, key.id])
    |> Repo.all()
    |> Enum.map(&described/1)
  end

  @doc """
  Mints a second root that nodes are told to trust and nothing is signed with.

  The caller owes every node a render, and owes it in this transaction: what
  this changes is `trust_pem/0`, no ledger records it, and so nothing else
  would notice a node's document is behind. `Sixnet.Overlay.CARotation`
  is the caller.

  `{:error, :rotation_in_progress}` when two roots are already live. Two is
  the most a node is ever told to trust: retire one first.
  """
  @spec stage() :: {:ok, root()} | {:error, :rotation_in_progress | term()}
  def stage do
    with {:ok, _issuing} <- ensure_root() do
      Repo.transact(fn ->
        :ok = lock()

        case live_roots() do
          [_issuing] -> with {:ok, staged} <- mint_root(:staged), do: {:ok, view(staged)}
          _two -> {:error, :rotation_in_progress}
        end
      end)
    end
  end

  @doc """
  Moves issuance to the live root whose certificate has `fingerprint`.

  `from` is the state the caller expects that root to be in: `:staged` for a
  root that has never issued, `:superseded` to move issuance back to one that
  has. The root that was issuing becomes `superseded`: nodes go on trusting it
  and it keeps its key. That is the way out of a rotation that has gone wrong,
  for as long as neither root has been retired.

  Everything is decided under `overlay:ca:fleet` and `overlay:ca`, taken in
  that order before anything is read: the root is found by its fingerprint,
  checked against `from` and its expiry, and then `gate` is asked. `gate` is
  given the root and answers `{:ok, found}`, which comes back as `gate` beside
  the two roots, or `{:error, reason}`, which is returned and nothing is
  changed. It is where `Sixnet.Overlay.CARotation` asks whether nodes hold
  the root: a gateway that fetches a certificate after this is given one under
  it, and a node that does not hold it can no longer verify the gateway, nor
  fetch the document that would let it.

  Refusals, each of which changes nothing:

    * `{:error, :unknown_root}` — no root has that fingerprint;
    * `{:error, {:root_is, state}}` — it is not in `from`: it issues already,
      it is retired, or it is the other of `:staged` and `:superseded`;
    * `{:error, :expired}` — it is past its `not_after`.
  """
  @spec activate(String.t(), :staged | :superseded, (root() -> {:ok, term()} | {:error, term()})) ::
          {:ok, %{issuing: root(), superseded: root(), gate: term()}}
          | {:error, :unknown_root | {:root_is, atom()} | :expired | term()}
  def activate(fingerprint, from, gate \\ fn _root -> {:ok, nil} end)
      when is_binary(fingerprint) and from in [:staged, :superseded] and is_function(gate, 1) do
    Repo.transact(fn ->
      :ok = lock_fleet(:exclusive)
      :ok = lock()

      with {:ok, target} <- named(fingerprint),
           :ok <- in_state(target, [from]),
           :ok <- unexpired(target),
           {:ok, issuing} <- issuing_view(),
           {:ok, found} <- gate.(target) do
        # In this order: the index that allows one issuing root is checked at
        # each statement.
        set(issuing, state: :superseded)
        set(target, state: :issuing, activated_at: DateTime.utc_now())

        {:ok, %{issuing: view(target.id), superseded: view(issuing.id), gate: found}}
      end
    end)
  end

  @doc """
  Retires the live root whose certificate has `fingerprint`, and erases its key.

  After a rotation that is the root that used to issue. Before `activate/3` it
  is the staged one, and retiring it abandons the rotation. Either way the
  caller owes every node a render, as with `stage/0`.

  A root that has ever issued is retired only once the issuing root has
  signed a leaf since it began issuing: until then the certificate the gateway
  holds is one the retired root signed, and every node that took the new
  document would refuse it. `{:error, :gateway_not_reissued}` otherwise. Ever
  issued, and not "has a `last_issued_at`": a root from before that column
  existed has none, and is the one the gateway's certificate chains to. That
  the issuing root has signed a leaf is not that a gateway received it, or is
  serving it; see the runbook in `README.md`.

  `{:error, :unknown_root}` when no root has that fingerprint, and
  `{:error, {:root_is, state}}` for the root that issues and for one already
  retired.
  """
  @spec retire(String.t()) ::
          {:ok, root()}
          | {:error, :unknown_root | {:root_is, atom()} | :gateway_not_reissued}
  def retire(fingerprint) when is_binary(fingerprint) do
    Repo.transact(fn ->
      :ok = lock()

      with {:ok, target} <- named(fingerprint),
           :ok <- in_state(target, [:staged, :superseded]),
           {:ok, issuing} <- issuing_view() do
        if target.state == :staged or reissued?(issuing) do
          set(target,
            state: :retired,
            retired_at: DateTime.utc_now(),
            encrypted_private_key: nil
          )

          {:ok, view(target.id)}
        else
          {:error, :gateway_not_reissued}
        end
      end
    end)
  end

  @doc """
  Holds `overlay:ca:fleet` until the caller's transaction ends.

  `:shared` is for whatever makes a node: it waits while issuance is being
  moved, so the node it makes is either seen by that move's question or made
  after it. `:exclusive` is `activate/3`'s. See "The locks".
  """
  @spec lock_fleet(:shared | :exclusive) :: :ok
  def lock_fleet(:shared), do: advisory("pg_advisory_xact_lock_shared", @fleet_lock_key)
  def lock_fleet(:exclusive), do: advisory("pg_advisory_xact_lock", @fleet_lock_key)

  defp named(fingerprint) do
    case Enum.find(roots(), &(&1.fingerprint == fingerprint)) do
      nil -> {:error, :unknown_root}
      root -> {:ok, root}
    end
  end

  defp in_state(%{state: state}, expected) do
    if state in expected, do: :ok, else: {:error, {:root_is, state}}
  end

  defp unexpired(%{not_after: not_after}) do
    if DateTime.after?(DateTime.utc_now(), not_after), do: {:error, :expired}, else: :ok
  end

  defp issuing_view do
    case Enum.find(live_roots(), &(&1.state == :issuing)) do
      nil -> {:error, :no_issuing_root}
      root -> {:ok, root}
    end
  end

  # Whether this root has signed a leaf since it last began issuing. A root
  # with no `activated_at` has issued since it was minted.
  defp reissued?(%{last_issued_at: nil}), do: false
  defp reissued?(%{activated_at: nil}), do: true

  defp reissued?(%{last_issued_at: issued, activated_at: activated}),
    do: DateTime.compare(issued, activated) != :lt

  @typedoc """
  A freshly issued leaf, and the only place its private key ever exists.

  `ca_pem` rides along so the caller can check what it was given against what
  nodes are told to trust, and is the same bytes `trust_pem/0` answers: the
  root that signed the leaf, and beside it the other live root if there is one.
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
  A ninety-day server certificate for the gateway, signed by the issuing root.

  `hostname` is the name nodes dial the mothership by and the one they verify —
  the `dNSName` SAN. `addresses` are the gateway's overlay addresses, one per
  organization it holds a grant in, and become `iPAddress` SANs: nothing
  verifies against those in the ordinary path, but an operator connecting to a
  literal address should not be told the certificate is wrong.

  A **fresh key every time**, returned to the caller and stored nowhere.
  Renewal is therefore just another call: the gateway asks again at two thirds
  of the leaf's life and swaps it in without a listener restart, and this app
  keeps no record of the leaf it would have to expire. What it does keep is
  when the issuing root last signed one, `last_issued_at`, which is how
  `retire/1` knows the gateway has been given a certificate under it.

  Ninety days rather than a year because the renewal path is the only thing
  that proves the issuing path still works. A certificate nobody has replaced
  is a certificate nobody has tested replacing.

  Raises on an address that is not a well-formed IPv6 literal. Whether an
  address is one the *caller* may name is a different question and is
  `Sixnet.Overlay.issue_gateway_cert/1`'s, at the door. Raises too when the
  issuing root is past its `not_after`; see `refuse_expired/1`.
  """
  @spec issue_gateway_cert(keyword()) :: {:ok, leaf()} | {:error, term()}
  def issue_gateway_cert(opts) do
    hostname = Keyword.fetch!(opts, :hostname)
    addresses = Keyword.fetch!(opts, :addresses)

    with {:ok, _root} <- ensure_root() do
      Repo.transact(fn ->
        case stamp_issuing() do
          %CAKey{} = root ->
            root = refuse_expired(root)

            {:ok, sign_gateway_cert(root, hostname, addresses, Enum.join(live_certificates()))}

          nil ->
            {:error, :no_issuing_root}
        end
      end)
    end
  end

  # The update is the read. It holds the issuing row until the leaf is signed
  # and the transaction commits, so issuance cannot move in between; see "The
  # lock".
  #
  # Twice, because of the one moment it can miss. A statement that waited on
  # `activate/3` wakes to find the row it was waiting for no longer issuing,
  # and it cannot see the row that now is: that one was not issuing when the
  # statement began. A second statement begins after the move and finds it.
  defp stamp_issuing(attempts \\ 2) do
    issuing =
      from(key in CAKey,
        where: key.label == ^@root_label and key.state == :issuing,
        select: key
      )

    case Repo.update_all(issuing, set: [last_issued_at: DateTime.utc_now()]) do
      {1, [root]} -> root
      {0, []} when attempts > 1 -> stamp_issuing(attempts - 1)
      {0, []} -> nil
    end
  end

  defp sign_gateway_cert(%CAKey{} = root, hostname, addresses, trust_pem) do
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
        # rather than recomposed. A chain is built by matching this field to
        # the issuer's subject byte for byte, and every root has a name of its
        # own (`root_common_name/1`), so the only spelling of it that is sure
        # to match is the one in the certificate of the root signing here.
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
      ca_pem: trust_pem,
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

  defp lock, do: advisory("pg_advisory_xact_lock", @lock_key)

  defp advisory(function, key) do
    Ecto.Adapters.SQL.query!(Repo, "SELECT #{function}(hashtextextended($1::text, 0))", [key])

    :ok
  end

  defp mint_root_once do
    Repo.transact(fn ->
      :ok = lock()

      # Read again, under the lock. The read in `ensure_root/0` raced every
      # other caller by design, and the loser of that race finds the winner's
      # row here. Two callers do not find it, and the partial unique index on
      # `label` refuses their second root: a writer that took no lock, and a
      # render, whose reads are all of a moment from before this lock
      # (`Sixnet.Snapshot`). That render fails and its queue runs it again.
      case issuing_root() do
        %CAKey{} = root ->
          {:ok, root}

        nil ->
          if Repo.exists?(from(key in CAKey, where: key.label == ^@root_label)),
            do: {:error, :no_issuing_root},
            else: mint_root(:issuing)
      end
    end)
  end

  defp issuing_root do
    Repo.one(from(key in CAKey, where: key.label == ^@root_label and key.state == :issuing))
  end

  # Every read below this line leaves the key where it is: the column is not
  # selected, so it is not decrypted and is in no struct.
  defp views do
    from(key in CAKey,
      where: key.label == ^@root_label,
      select:
        map(key, [
          :id,
          :state,
          :certificate_pem,
          :not_before,
          :not_after,
          :inserted_at,
          :activated_at,
          :last_issued_at,
          :retired_at
        ])
    )
  end

  # The roots a node is told to trust, oldest first. The order is the order of
  # `trust_pem/0`, and is why it does not move when issuance does.
  defp live do
    from(key in CAKey,
      where: key.label == ^@root_label and key.state != :retired,
      order_by: [key.inserted_at, key.id]
    )
  end

  defp live_certificates, do: Repo.all(from(key in live(), select: key.certificate_pem))

  defp live_roots do
    from(key in views(), where: key.state != :retired, order_by: [key.inserted_at, key.id])
    |> Repo.all()
    |> Enum.map(&described/1)
  end

  defp view(%CAKey{id: id}), do: view(id)

  defp view(id) when is_binary(id),
    do: from(key in views(), where: key.id == ^id) |> Repo.one!() |> described()

  defp set(%{id: id}, fields) do
    {1, _rows} =
      Repo.update_all(
        from(key in CAKey, where: key.id == ^id),
        set: Keyword.put(fields, :updated_at, DateTime.utc_now())
      )

    :ok
  end

  # What a person is shown of a root: the name its leaves carry as their
  # issuer, the identifier of its key, and the fingerprint it is named by. All
  # three are read off the certificate, so they are what a verifier sees and
  # not what this app remembers minting.
  defp described(row) do
    der = der(row.certificate_pem)
    tbs = der |> :public_key.pkix_decode_cert(:otp) |> otp_certificate(:tbsCertificate)

    subject_public_key_info(subjectPublicKey: ec_point(point: point)) =
      tbs_certificate(tbs, :subjectPublicKeyInfo)

    Map.merge(row, %{
      name: common_name_of(tbs_certificate(tbs, :subject)),
      key_id: Base.encode16(:crypto.hash(:sha, point), case: :lower),
      fingerprint: Base.encode16(:crypto.hash(:sha256, der), case: :lower)
    })
  end

  defp common_name_of({:rdnSequence, names}) do
    names
    |> List.flatten()
    |> Enum.find_value(fn attribute ->
      case attribute do
        attribute_type_and_value(type: @id_at_common_name, value: {_string_type, name}) ->
          to_string(name)

        attribute_type_and_value(type: @id_at_common_name, value: name) ->
          to_string(name)

        _other ->
          nil
      end
    end)
  end

  # A root past its `not_after` signs nothing, and this refuses rather than
  # falls back: quietly using it would sign leaves that every node rejects
  # while telling the gateway its renewal succeeded. Replacing the root is what
  # fixes this, and has to be finished before the day: a node can only be told
  # about a successor through a gateway whose certificate it still accepts
  # (`README.md`, "Replacing the certificate authority's root").
  #
  # The message carries dates and no key material: an exception is a crash
  # report, a log line and a Sentry event.
  defp refuse_expired(%CAKey{} = root) do
    if DateTime.after?(DateTime.utc_now(), root.not_after) do
      raise "overlay CA: the issuing root expired at #{DateTime.to_iso8601(root.not_after)} " <>
              "and nothing may be issued under it. Move issuance to a root that has not " <>
              "expired: Sixnet.Release.ca_stage/0, then ca_activate/2. Nodes that never " <>
              "held the new root have to join again."
    else
      root
    end
  end

  defp mint_root(state) do
    key = generate_key()
    name = root_common_name(key)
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
        issuer: common_name(name),
        validity: validity(notBefore: asn1_time(not_before), notAfter: asn1_time(not_after)),
        subject: common_name(name),
        subjectPublicKeyInfo: public_key_info(key),
        extensions: [
          # `pathLenConstraint: 0`: this root signs end-entity certificates and
          # nothing that could sign another. A root is replaced by another
          # root, never by something it signed, so saying so in the certificate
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
      state: state,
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

  # A name per root, so the issuer on a leaf says which root signed it — to a
  # chain builder, which matches issuer to subject, and to a person reading
  # `openssl x509 -issuer`. Eight hex digits of the key identifier is the part
  # `Sixnet.Overlay.CARotation.status/0` prints beside each root.
  defp root_common_name(key) do
    @root_common_name <>
      " " <> (key |> key_identifier() |> Base.encode16(case: :lower) |> binary_part(0, 8))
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
