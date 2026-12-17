defmodule SixnetAccounts.Mailer.Smtp do
  @moduledoc """
  Reads `SMTP_URL`.

  `smtp://USER:PASS@HOST:587` must move to TLS before it signs in, and
  `smtps://USER:PASS@HOST:465` is TLS from the first byte. Either way the
  server's certificate is checked. There is no way to ask for neither.
  """

  @spec options(String.t() | nil) :: keyword()
  def options(nil), do: []

  def options(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "smtp", host: host} = uri when is_binary(host) and host != "" ->
        common(uri, 587) ++ [ssl: false, tls: :always, tls_options: tls(host)]

      %URI{scheme: "smtps", host: host} = uri when is_binary(host) and host != "" ->
        common(uri, 465) ++ [ssl: true, tls: :never, sockopts: tls(host)]

      # The address may hold a password, so it is not repeated.
      _other ->
        raise ArgumentError, "SMTP_URL must be smtp://USER:PASS@HOST:PORT or smtps://..."
    end
  end

  defp common(uri, default_port) do
    [relay: uri.host, port: uri.port || default_port, retries: 2] ++ sign_in(uri.userinfo)
  end

  defp sign_in(nil), do: [auth: :never]

  defp sign_in(userinfo) do
    case userinfo |> String.split(":", parts: 2) |> Enum.map(&URI.decode/1) do
      [username, password] -> [auth: :always, username: username, password: password]
      [_username] -> raise ArgumentError, "SMTP_URL has a name and no password"
    end
  end

  defp tls(host) do
    [
      versions: [:"tlsv1.2", :"tlsv1.3"],
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 10,
      server_name_indication: String.to_charlist(host),
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]
  end
end
