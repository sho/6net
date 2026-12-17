defmodule SixnetAccountsWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :sixnet_accounts

  # What one browser is in the middle of: its form token now. Who is signed in
  # is another cookie (`SixnetAccountsWeb.SignedIn`). The `__Host-` prefix stops
  # any other 6net.io host from setting either.
  @browser_options [
    store: :cookie,
    key: "__Host-6net_browser",
    signing_salt: "q7Xw2LfT",
    encryption_salt: "Vb9kRm4H",
    same_site: "Lax",
    secure: true,
    http_only: true,
    path: "/"
  ]

  plug Plug.Static,
    at: "/",
    from: :sixnet_accounts,
    gzip: false,
    only: SixnetAccountsWeb.static_paths()

  if code_reloading? do
    plug Phoenix.CodeReloader
  end

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library(),
    length: 64_000

  plug Plug.Head
  plug Plug.Session, @browser_options
  plug SixnetAccountsWeb.Router
end
