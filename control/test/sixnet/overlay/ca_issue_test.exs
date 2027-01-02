defmodule Sixnet.Overlay.CAIssueTest do
  @moduledoc """
  The leaf the gateway terminates TLS with.

  Two things have to be true of it and everything here is one of them. It has
  to **chain**, because a node that cannot build a path from the root in its
  config document to the certificate the gateway presents will refuse the
  connection and have no way to say why. And it has to be **narrow** — a server
  certificate for the gateway's addresses and the platform's name, not a CA,
  not a client credential — because the root that signs it is trusted
  absolutely by every node in the fleet.

  The last two are the honest ones: a real TLS handshake against a real socket,
  verifying the way a node does, by the address it dials.
  """

  use Sixnet.DataCase, async: true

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

  @hostname "sixnet.internal"
  @address "fd06:6e7:0:1::a"
  @second_address "fd06:6e7:0:2::a"

  defp issue(opts \\ []) do
    {:ok, leaf} =
      CA.issue_gateway_cert(
        hostname: Keyword.get(opts, :hostname, @hostname),
        addresses: Keyword.get(opts, :addresses, [@address])
      )

    leaf
  end

  # Issue's one clock read, kept to the whole second, falls between two reads
  # taken either side of the call: no earlier than the first one's second and
  # no later than the second read.
  defp assert_issued_within(issued_at, before, later) do
    assert DateTime.compare(issued_at, DateTime.truncate(before, :second)) in [:eq, :gt],
           "issued at #{issued_at}, before the call began at #{before}"

    assert DateTime.compare(issued_at, later) in [:eq, :lt],
           "issued at #{issued_at}, after the call returned at #{later}"
  end

  describe "issue_gateway_cert/1" do
    test "the leaf chains to the root" do
      leaf = issue()

      assert {:ok, _} = :public_key.pkix_path_validation(der(leaf.ca_pem), [der(leaf)], [])
    end

    test "both root and leaf cover a validator clock almost five minutes behind issuance" do
      leaf = issue()

      # The root and leaf may be issued on opposite sides of a second boundary.
      issued_at = DateTime.add(leaf.not_before, 300, :second)

      validator =
        issued_at
        |> DateTime.to_naive()
        |> NaiveDateTime.to_erl()
        |> :calendar.datetime_to_gregorian_seconds()
        |> Kernel.-(299)

      # Decode the signed bytes, not the date fields returned alongside them.
      for {label, pem} <- [{:root, leaf.ca_pem}, {:leaf, leaf.certificate_pem}] do
        certificate = decode(pem)

        {:Validity, not_before, not_after} =
          tbs_certificate(otp_certificate(certificate, :tbsCertificate), :validity)

        start = :pubkey_cert.time_str_2_gregorian_sec(not_before)
        finish = :pubkey_cert.time_str_2_gregorian_sec(not_after)

        assert start <= validator and validator <= finish,
               inspect(%{
                 certificate: label,
                 not_before: not_before,
                 not_after: not_after,
                 validator: validator
               })
      end
    end

    test "it carries the root along, and it is the same root trust_pem/0 answers" do
      leaf = issue()

      assert leaf.ca_pem == CA.trust_pem()
      assert leaf.ca_pem =~ "BEGIN CERTIFICATE"
    end

    test "the hostname is a dNSName SAN and every address is an iPAddress SAN" do
      leaf = issue(addresses: [@address, @second_address])

      assert {:dNSName, ~c"sixnet.internal"} in sans(leaf)

      assert {:iPAddress, <<0xFD, 0x06, 0x06, 0xE7, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0xA>>} in sans(
               leaf
             )

      assert {:iPAddress, <<0xFD, 0x06, 0x06, 0xE7, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0xA>>} in sans(
               leaf
             )
    end

    test "a leaf issued for no addresses still names the hostname" do
      leaf = issue(addresses: [])

      assert sans(leaf) == [dNSName: ~c"sixnet.internal"]
    end

    test "it is not a CA and can only be a server" do
      leaf = issue()

      assert basic_constraints(cA: false) = extension_value(leaf, {2, 5, 29, 19})
      assert extension_value(leaf, {2, 5, 29, 37}) == [{1, 3, 6, 1, 5, 5, 7, 3, 1}]
    end

    test "the key signs and never enciphers, because it is an ECDSA key" do
      leaf = issue()

      assert extension_value(leaf, {2, 5, 29, 15}) == [:digitalSignature]
    end

    test "it lives ninety days from the moment it was issued" do
      issued_before = DateTime.utc_now()
      leaf = issue()
      issued_after = DateTime.utc_now()

      # Ninety days from ISSUE, not ninety days from `not_before` — the
      # backdating below is tolerance for a skewed clock, not extra life.
      # Issue reads the clock once, somewhere inside this bracket, and keeps
      # the whole second. The bracket is as wide as issue() took: a fixed
      # slack of one second failed when minting the root took longer under
      # load (90 days less 2 s, T-224).
      issued_at = DateTime.add(leaf.not_after, -90, :day)

      assert issued_at == DateTime.truncate(issued_at, :second)
      assert_issued_within(issued_at, issued_before, issued_after)
    end

    test "it is backdated five minutes, so a node running slow still accepts it" do
      issued_before = DateTime.utc_now()
      leaf = issue()
      issued_after = DateTime.utc_now()

      issued_at = DateTime.add(leaf.not_before, 300, :second)

      assert DateTime.before?(leaf.not_before, issued_before)
      assert_issued_within(issued_at, issued_before, issued_after)
      assert DateTime.diff(leaf.not_after, leaf.not_before, :second) == 90 * 86_400 + 300
    end

    test "its authority key identifier names the root that signed it" do
      leaf = issue()
      root = decode(CA.trust_pem())

      {:AuthorityKeyIdentifier, authority, _issuer, _serial} =
        extension_value(leaf, {2, 5, 29, 35})

      assert authority == extension_value(root, {2, 5, 29, 14})
    end

    test "two issues produce different serials and different keys" do
      first = issue()
      second = issue()

      refute first.serial == second.serial
      refute first.private_key_pem == second.private_key_pem
      refute first.certificate_pem == second.certificate_pem
    end

    test "the private key comes back to the caller and is persisted nowhere" do
      leaf = issue()

      assert leaf.private_key_pem =~ "BEGIN EC PRIVATE KEY"

      # Still only the root. A leaf this app remembered would be a leaf it
      # would then have to expire.
      assert Repo.aggregate(CAKey, :count) == 1
    end

    test "it mints the root when there is none, so the first issue needs no setup" do
      assert Repo.aggregate(CAKey, :count) == 0

      assert issue().ca_pem =~ "BEGIN CERTIFICATE"
      assert Repo.aggregate(CAKey, :count) == 1
    end

    test "a leaf and its key really terminate TLS for a client that trusts only the root" do
      leaf = issue(addresses: [@address, @second_address])

      for address <- [@address, @second_address] do
        assert handshake(leaf, address) == {:ok, "over the overlay"}
      end
    end

    test "a client that dialled an address the leaf does not name refuses it" do
      assert {:error, {:tls_alert, {:bad_certificate, said}}} =
               handshake(issue(addresses: [@address]), @second_address)

      assert to_string(said) =~ "hostname_check_failed"
    end
  end

  # What a client reads over a real socket from a server with this leaf, having
  # dialled `address`. It verifies the way a node verifies: this root and no
  # other, and the address it dialled.
  defp handshake(leaf, address) do
    {:ok, listener} =
      :ssl.listen(0,
        binary: true,
        active: false,
        reuseaddr: true,
        cert: der(leaf),
        key: {:ECPrivateKey, :public_key.der_encode(:ECPrivateKey, private_key(leaf))}
      )

    {:ok, {_address, port}} = :ssl.sockname(listener)

    server =
      Task.async(fn ->
        with {:ok, socket} <- :ssl.transport_accept(listener, 5_000),
             {:ok, handshaken} <- :ssl.handshake(socket, 5_000) do
          :ssl.send(handshaken, "over the overlay")
        end
      end)

    # An address given here is verified as one, against the `iPAddress` SANs.
    connected =
      :ssl.connect(
        ~c"127.0.0.1",
        port,
        [
          binary: true,
          active: false,
          verify: :verify_peer,
          cacerts: [der(leaf.ca_pem)],
          server_name_indication: String.to_charlist(address)
        ],
        5_000
      )

    received = with {:ok, client} <- connected, do: :ssl.recv(client, 0, 5_000)

    Task.await(server)
    :ssl.close(listener)
    received
  end

  defp der(%{certificate_pem: certificate_pem}), do: der(certificate_pem)

  defp der(pem) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)
    der
  end

  defp private_key(%{private_key_pem: private_key_pem}) do
    [entry] = :public_key.pem_decode(private_key_pem)
    :public_key.pem_entry_decode(entry)
  end

  defp decode(%{certificate_pem: certificate_pem}), do: decode(certificate_pem)
  defp decode(pem), do: :public_key.pkix_decode_cert(der(pem), :otp)

  defp extension_value(certificate_or_leaf, oid) do
    tbs_certificate(extensions: extensions) =
      certificate_or_leaf |> otp_certificate_of() |> otp_certificate(:tbsCertificate)

    extensions
    |> Enum.find(&(extension(&1, :extnID) == oid))
    |> extension(:extnValue)
  end

  defp otp_certificate_of(certificate) when Record.is_record(certificate, :OTPCertificate),
    do: certificate

  defp otp_certificate_of(leaf), do: decode(leaf)

  defp sans(leaf), do: extension_value(leaf, {2, 5, 29, 17})
end
