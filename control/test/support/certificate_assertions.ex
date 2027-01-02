defmodule Sixnet.CertificateAssertions do
  @moduledoc "Test assertions that retain certificate validity evidence on failure."

  import ExUnit.Assertions

  require Record

  Record.defrecordp(
    :certificate,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :tbs,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  @doc "The addresses a certificate names, in its own order, as `:inet` spells them."
  def named_addresses(pem) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)

    certificate(tbsCertificate: tbs(extensions: extensions)) =
      :public_key.pkix_decode_cert(der, :otp)

    {:Extension, _oid, _critical, names} = List.keyfind(extensions, {2, 5, 29, 17}, 1)

    for {:iPAddress, octets} <- names do
      tuple = List.to_tuple(for <<part::16 <- octets>>, do: part)
      tuple |> :inet.ntoa() |> to_string()
    end
  end

  def assert_valid_chain(root, chain) do
    # OTP reads calendar:universal_time internally, with no clock option. These
    # samples bracket that read; DateTime.utc_now is the minting clock instead.
    mint_clock = DateTime.utc_now()
    validator_before = :calendar.universal_time()
    result = :public_key.pkix_path_validation(root, chain, [])
    validator_after = :calendar.universal_time()

    if not match?({:ok, _}, result) do
      evidence = %{
        result: result,
        mint_clock: mint_clock,
        validator_utc_before: validator_before,
        validator_utc_after: validator_after,
        validity_root_then_chain: Enum.map([root | chain], &validity/1)
      }

      flunk(inspect(evidence, pretty: true, limit: :infinity))
    end
  end

  defp validity(der) do
    decoded = :public_key.pkix_decode_cert(der, :otp)
    tbs(certificate(decoded, :tbsCertificate), :validity)
  end
end
