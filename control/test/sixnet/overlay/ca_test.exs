defmodule Sixnet.Overlay.CATest do
  @moduledoc """
  The internal root the gateway's TLS identity chains to (master §0, §2.5).

  A node trusts this root and nothing else, so the tests are about the two
  things that makes true: the certificate really is a CA certificate with the
  life and the key usage a ten-year internal root should have, and the private
  key behind it is never anywhere a person or a log can read it.

  One more, at the end: nothing is signed with a root the clock has passed,
  because issuing under a dead root would hand the gateway leaves every node
  rejects. Replacing a root is `Sixnet.Overlay.CARotationTest`'s.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.CertificateAssertions

  require Record

  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.CAKey

  Record.defrecordp(
    :otp_certificate,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :tbs_certificate,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :basic_constraints,
    :BasicConstraints,
    Record.extract(:BasicConstraints, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  describe "ensure_root/0" do
    test "creates one root and hands the same one back on every later call" do
      assert {:ok, first} = CA.ensure_root()
      assert {:ok, second} = CA.ensure_root()

      assert first.id == second.id
      assert first.certificate_pem == second.certificate_pem
      assert Repo.aggregate(CAKey, :count) == 1
    end

    test "the root is labelled, issuing, and dated the way the row says" do
      assert {:ok, root} = CA.ensure_root()

      assert root.label == "root"
      assert root.state == :issuing
      assert root.retired_at == nil
      assert DateTime.compare(root.not_after, root.not_before) == :gt
    end

    test "the root is a CA certificate with a ten-year life and certificate-signing use" do
      assert {:ok, root} = CA.ensure_root()

      certificate = decode(root.certificate_pem)

      assert basic_constraints(cA: true) = extension_value(certificate, {2, 5, 29, 19})
      assert :keyCertSign in extension_value(certificate, {2, 5, 29, 15})
      assert :cRLSign in extension_value(certificate, {2, 5, 29, 15})
      assert DateTime.diff(root.not_after, root.not_before, :second) == 3650 * 86_400 + 300
    end

    test "backdating does not move the root expiry away from ten years after issuance" do
      before_issue = DateTime.utc_now() |> DateTime.truncate(:second)
      assert {:ok, root} = CA.ensure_root()
      after_issue = DateTime.utc_now() |> DateTime.truncate(:second)

      assert DateTime.compare(root.not_after, DateTime.add(before_issue, 3650, :day)) in [
               :eq,
               :gt
             ]

      assert DateTime.compare(root.not_after, DateTime.add(after_issue, 3650, :day)) in [:eq, :lt]
    end

    test "it may sign leaves and nothing that could sign anything else" do
      assert {:ok, root} = CA.ensure_root()

      certificate = decode(root.certificate_pem)

      assert basic_constraints(cA: true, pathLenConstraint: 0) =
               extension_value(certificate, {2, 5, 29, 19})
    end

    test "basicConstraints and keyUsage are critical, as RFC 5280 requires of a CA" do
      assert {:ok, root} = CA.ensure_root()

      certificate = decode(root.certificate_pem)

      assert extension(critical: true) = find_extension(certificate, {2, 5, 29, 19})
      assert extension(critical: true) = find_extension(certificate, {2, 5, 29, 15})
    end

    test "the root is self-signed: it validates as its own one-certificate chain" do
      assert {:ok, root} = CA.ensure_root()

      der = der(root.certificate_pem)

      assert_valid_chain(der, [])
      assert :public_key.pkix_is_self_signed(der)
    end

    test "the serial is random, so two installations do not mint the same one" do
      assert {:ok, root} = CA.ensure_root()

      certificate = decode(root.certificate_pem)
      tbs_certificate(serialNumber: serial) = otp_certificate(certificate, :tbsCertificate)

      assert is_integer(serial)
      assert serial > 0
    end
  end

  describe "the private key" do
    test "is encrypted at rest — the raw column is not a PEM" do
      assert {:ok, _root} = CA.ensure_root()

      [stored] = Repo.all(from(key in "overlay_ca_keys", select: key.encrypted_private_key))

      assert is_binary(stored)
      refute stored =~ "BEGIN EC PRIVATE KEY"
      refute stored =~ "PRIVATE KEY"
    end

    test "is not in the struct's inspect output" do
      assert {:ok, root} = CA.ensure_root()

      inspected = inspect(root)

      refute inspected =~ "PRIVATE KEY"
      refute inspected =~ root.encrypted_private_key
    end

    test "decrypts on the way back out of the database" do
      assert {:ok, root} = CA.ensure_root()

      # Not a claim about the API — nothing outside `Sixnet.Overlay.CA`
      # should read this field — but about the storage. Nothing else in this
      # file would fail if the ciphertext could be written and not read.
      assert Repo.get!(CAKey, root.id).encrypted_private_key =~ "BEGIN EC PRIVATE KEY"
    end
  end

  describe "trust_pem/0" do
    test "returns the certificate and never the key" do
      pem = CA.trust_pem()

      assert pem =~ "BEGIN CERTIFICATE"
      refute pem =~ "PRIVATE KEY"
    end

    test "mints the root when there is none, so a first render cannot pin nothing" do
      assert Repo.aggregate(CAKey, :count) == 0

      assert CA.trust_pem() =~ "BEGIN CERTIFICATE"
      assert Repo.aggregate(CAKey, :count) == 1
    end

    test "with one root, is the same bytes as the row ensure_root/0 answers with" do
      assert {:ok, root} = CA.ensure_root()

      assert CA.trust_pem() == root.certificate_pem
    end
  end

  describe "a table with rows and no issuing root" do
    test "is refused, and no root is minted behind it" do
      {:ok, root} = CA.ensure_root()

      # Nothing writes this. It is what a restore of half a table would be.
      Repo.update_all(CAKey,
        set: [state: :retired, retired_at: DateTime.utc_now(), encrypted_private_key: nil]
      )

      assert CA.ensure_root() == {:error, :no_issuing_root}
      assert_raise RuntimeError, ~r/could not read or mint/, fn -> CA.trust_pem() end
      assert Repo.all(from(key in CAKey, select: key.id)) == [root.id]
    end
  end

  describe "an issuing root past its not_after" do
    test "signs nothing, and nothing is minted behind it" do
      expired_root()

      assert_raise RuntimeError, ~r/expired/, fn -> issue() end

      assert Repo.aggregate(CAKey, :count) == 1
    end

    test "is still what a node is told to trust, so a render does not fail on the day" do
      root = expired_root()

      assert CA.trust_pem() == root.certificate_pem
    end

    test "the refusal says when it expired, what to run, and carries no key material" do
      root = expired_root()

      message = assert_raise(RuntimeError, fn -> issue() end).message

      assert message =~ DateTime.to_iso8601(root.not_after)
      assert message =~ "ca_stage"
      refute message =~ "PRIVATE KEY"
      refute message =~ decrypted_key(root)
    end
  end

  defp issue do
    CA.issue_gateway_cert(hostname: "sixnet.internal", addresses: ["fd06:6e7::1"])
  end

  # A root the clock has passed. The refusal is decided on the row's dates, so
  # moving those is enough, and the certificate stays one that can be read.
  defp expired_root do
    {:ok, root} = CA.ensure_root()
    now = DateTime.utc_now()

    Repo.update_all(from(key in CAKey, where: key.id == ^root.id),
      set: [not_before: DateTime.add(now, -3650, :day), not_after: DateTime.add(now, -1, :day)]
    )

    Repo.get!(CAKey, root.id)
  end

  # The base64 body of the root's key, which is what a message must not carry.
  defp decrypted_key(%CAKey{encrypted_private_key: pem}) do
    pem |> String.split("\n", trim: true) |> Enum.at(1)
  end

  defp der(pem) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)
    der
  end

  defp decode(pem), do: :public_key.pkix_decode_cert(der(pem), :otp)

  defp find_extension(certificate, oid) do
    tbs_certificate(extensions: extensions) = otp_certificate(certificate, :tbsCertificate)

    Enum.find(extensions, &(extension(&1, :extnID) == oid))
  end

  defp extension_value(certificate, oid),
    do: certificate |> find_extension(oid) |> extension(:extnValue)
end
