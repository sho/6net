defmodule SixnetAccountsWeb.Router do
  use SixnetAccountsWeb, :router

  # Our own files only, forms to ourselves only, and no framing.
  @content_security_policy "default-src 'none'; script-src 'self'; style-src 'self'; " <>
                             "img-src 'self'; connect-src 'self'; form-action 'self'; " <>
                             "base-uri 'none'; frame-ancestors 'none'"

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_flash
    plug :protect_from_forgery

    plug :put_secure_browser_headers, %{
      "content-security-policy" => @content_security_policy,
      "referrer-policy" => "same-origin",
      "cache-control" => "no-store"
    }

    plug :put_root_layout, html: {SixnetAccountsWeb.Layouts, :root}
    plug SixnetAccountsWeb.SignedIn
  end

  pipeline :browser_json do
    plug :accepts, ["json"]
    plug :fetch_session
    plug :protect_from_forgery

    plug :put_secure_browser_headers, %{
      "content-security-policy" => @content_security_policy,
      "referrer-policy" => "same-origin",
      "cache-control" => "no-store"
    }

    plug SixnetAccountsWeb.SignedIn
  end

  pipeline :signed_in do
    plug SixnetAccountsWeb.SignedIn, :required
  end

  pipeline :signed_in_json do
    plug SixnetAccountsWeb.SignedIn, :required_json
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # The CLI: no cookie, no session, no form token. What it is given is never
  # to be kept by anything between.
  pipeline :cli do
    plug :accepts, ["json"]
    plug :put_secure_browser_headers, %{"cache-control" => "no-store"}
  end

  pipeline :cli_token do
    plug SixnetAccountsWeb.CliAuth
  end

  scope "/", SixnetAccountsWeb do
    pipe_through :api

    get "/healthz", HealthController, :healthz, log: false
    get "/readyz", HealthController, :readyz, log: false
  end

  # A device that signed in holds this service's address as the one to leave
  # at, so `6net leave` asks here. It is passed on to the control plane.
  scope "/overlay/self", SixnetAccountsWeb do
    pipe_through :cli

    post "/revoke", NodeWithdrawalController, :revoke, log: false
  end

  # OAuth device authorisation (RFC 8628), for `6net login`.
  scope "/oauth", SixnetAccountsWeb do
    pipe_through :cli

    post "/device_authorization", OAuthController, :device_authorization
    post "/token", OAuthController, :token
  end

  scope "/cli/v1", SixnetAccountsWeb do
    pipe_through [:cli, :cli_token]

    get "/me", CliController, :me
    post "/devices", CliController, :enrol
    get "/devices", CliController, :devices
    put "/device", CliController, :bind
    delete "/device", CliController, :remove
    put "/device/shares", CliController, :share
    delete "/device/shares", CliController, :unshare
    get "/orgs/:slug/policy", CliController, :show_policy
    put "/orgs/:slug/policy", CliController, :put_policy
    delete "/orgs/:slug/policy", CliController, :delete_policy
    post "/orgs/:slug/policy/validate", CliController, :validate_policy
    put "/orgs/:slug/nodes/:node_id/tags", CliController, :set_node_tags
    get "/orgs/:slug/links", CliController, :list_links
    post "/orgs/:slug/links", CliController, :offer_link
    post "/orgs/:slug/links/accept", CliController, :accept_link
    delete "/orgs/:slug/links/:link_id", CliController, :revoke_link
    post "/invites/accept", CliController, :accept_invite
    delete "/token", CliController, :end_token
  end

  scope "/", SixnetAccountsWeb do
    pipe_through :browser

    get "/login", LoginController, :new
    post "/login", LoginController, :create
    get "/login/email", LoginController, :link
    post "/login/email", LoginController, :use_link
    post "/auth/github", GitHubController, :start_sign_in
    get "/auth/github/callback", GitHubController, :callback
    post "/logout", LoginController, :sign_out

    # The token is in the fragment: opening the link shows a page and uses
    # nothing up. The form on it keeps the token in this browser's session.
    get "/invites", InviteController, :link
    post "/invites", InviteController, :hold

    # A code in the link only fills the form in, and is kept in this
    # browser's session while the person signs in.
    get "/device", DeviceController, :new
  end

  scope "/", SixnetAccountsWeb do
    pipe_through :browser_json

    post "/auth/passkey/options", PasskeyController, :sign_in_options
    post "/auth/passkey", PasskeyController, :sign_in
  end

  scope "/", SixnetAccountsWeb do
    pipe_through [:browser, :signed_in]

    get "/", HomeController, :show
    get "/account", AccountController, :show
    get "/account/delete", AccountController, :confirm_delete
    post "/account/delete", AccountController, :delete
    post "/account/github/connect", GitHubController, :start_connect
    post "/account/github/disconnect", GitHubController, :disconnect
    post "/account/passkeys/:id/delete", PasskeyController, :delete
    post "/logout/everywhere", LoginController, :sign_out_everywhere
    post "/account/cli_tokens/:id/revoke", AccountController, :revoke_cli_token

    post "/device", DeviceController, :claim
    post "/device/approve", DeviceController, :approve
    post "/device/deny", DeviceController, :deny
    get "/devices/:node_id", DevicesController, :show
    post "/devices/:node_id/remove", DevicesController, :remove
    post "/devices/:node_id/orgs/:slug/keep-out", DevicesController, :keep_out
    post "/devices/:node_id/orgs/:slug/let-back", DevicesController, :let_back

    get "/invites/confirm", InviteController, :confirm
    post "/invites/accept", InviteController, :accept
    post "/invites/decline", InviteController, :decline

    post "/orgs", OrgController, :create
    get "/orgs/:slug", OrgController, :show
    get "/orgs/:slug/check", InspectionController, :check
    get "/orgs/:slug/refusals", InspectionController, :refusals
    get "/orgs/:slug/activity", InspectionController, :activity
    get "/orgs/:slug/devices", ApprovalController, :show
    post "/orgs/:slug/devices/approval", ApprovalController, :set
    post "/orgs/:slug/devices/:node_id/let-in", ApprovalController, :let_in
    get "/orgs/:slug/devices/:node_id/take-out", ApprovalController, :confirm_take_out
    post "/orgs/:slug/devices/:node_id/take-out", ApprovalController, :take_out
    get "/orgs/:slug/policy", PolicyController, :show
    post "/orgs/:slug/policy", PolicyController, :save
    post "/orgs/:slug/policy/validate", PolicyController, :validate
    post "/orgs/:slug/policy/clear", PolicyController, :clear
    post "/orgs/:slug/nodes/:node_id/tags", PolicyController, :set_node_tags
    post "/orgs/:slug/links/offer", PolicyController, :offer_link
    post "/orgs/:slug/links/accept", PolicyController, :accept_link
    post "/orgs/:slug/links/:link_id/revoke", PolicyController, :revoke_link
    post "/orgs/:slug/name", OrgController, :rename
    post "/orgs/:slug/invites", OrgController, :invite
    post "/orgs/:slug/invites/:id/revoke", OrgController, :revoke_invite
    post "/orgs/:slug/members/:account_id/role", OrgController, :set_role
    post "/orgs/:slug/members/:account_id/remove", OrgController, :remove_member
    post "/orgs/:slug/leave", OrgController, :leave
    post "/orgs/:slug/close", OrgController, :close
  end

  scope "/", SixnetAccountsWeb do
    pipe_through [:browser_json, :signed_in_json]

    post "/account/passkeys/options", PasskeyController, :register_options
    post "/account/passkeys", PasskeyController, :register
  end
end
