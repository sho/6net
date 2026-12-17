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

  scope "/", SixnetAccountsWeb do
    pipe_through :api

    get "/healthz", HealthController, :healthz, log: false
    get "/readyz", HealthController, :readyz, log: false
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

    get "/invites/confirm", InviteController, :confirm
    post "/invites/accept", InviteController, :accept
    post "/invites/decline", InviteController, :decline

    post "/orgs", OrgController, :create
    get "/orgs/:slug", OrgController, :show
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
