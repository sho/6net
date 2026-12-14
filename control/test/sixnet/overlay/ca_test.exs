defmodule Sixnet.Overlay.CATest do
  @moduledoc """
  The internal root the gateway's TLS identity chains to (master §0, §2.5).

  A node trusts this root and nothing else, so the tests are about the two
  things that makes true: the certificate really is a CA certificate with the
  life and the key usage a ten-year internal root should have, and the private
  key behind it is never anywhere a person or a log can read it.

  One more, at the end: a root the clock has passed is refused rather than
  served, because there is no rotation yet and issuing under a dead root would
  hand the gateway leaves every node rejects.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.CertificateAssertions

  require Record

  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.CAKey

  # Stands in for the private key of a root no test signs anything with, and is
  # what the expiry refusal is checked NOT to be carrying.
  @sentinel_key "sentinel: this string is not a key and must never be in a message"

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

    test "the root is labelled, live, and dated the way the row says" do
      assert {:ok, root} = CA.ensure_root()

      assert root.label == "root"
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

  describe "root_pem/0" do
    test "returns the certificate and never the key" do
      pem = CA.root_pem()

      assert pem =~ "BEGIN CERTIFICATE"
      refute pem =~ "PRIVATE KEY"
    end

    test "mints the root when there is none, so a first render cannot pin nothing" do
      assert Repo.aggregate(CAKey, :count) == 0

      assert CA.root_pem() =~ "BEGIN CERTIFICATE"
      assert Repo.aggregate(CAKey, :count) == 1
    end

    test "is the same bytes as the row ensure_root/0 answers with" do
      assert {:ok, root} = CA.ensure_root()

      assert CA.root_pem() == root.certificate_pem
    end
  end

  describe "a root past its not_after" do
    test "is refused rather than served, and nothing is minted behind it" do
      expired_root()

      assert_raise RuntimeError, ~r/expired/, fn -> CA.ensure_root() end
      assert_raise RuntimeError, ~r/expired/, fn -> CA.root_pem() end

      # A second root would collide with the partial unique index anyway. The
      # point is that this refuses loudly instead of trying.
      assert Repo.aggregate(CAKey, :count) == 1
    end

    test "the refusal says when it expired and carries no key material" do
      root = expired_root()

      message = assert_raise(RuntimeError, fn -> CA.root_pem() end).message

      assert message =~ DateTime.to_iso8601(root.not_after)
      assert message =~ "not implemented"
      refute message =~ @sentinel_key
      refute message =~ "PRIVATE KEY"
    end
  end

  # A root the clock has passed. The certificate and key are placeholders: no
  # code path reaches them, because refusing happens on the row's dates.
  defp expired_root do
    now = DateTime.utc_now()

    %CAKey{}
    |> CAKey.changeset(%{
      label: "root",
      certificate_pem: "-----BEGIN CERTIFICATE-----\nplaceholder\n-----END CERTIFICATE-----\n",
      encrypted_private_key: @sentinel_key,
      not_before: DateTime.add(now, -3650, :day),
      not_after: DateTime.add(now, -1, :day)
    })
    |> Repo.insert!()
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
