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
    post "/account/github/connect", GitHubController, :start_connect
    post "/account/github/disconnect", GitHubController, :disconnect
    post "/account/passkeys/:id/delete", PasskeyController, :delete
    post "/logout/everywhere", LoginController, :sign_out_everywhere
  end

  scope "/", SixnetAccountsWeb do
    pipe_through [:browser_json, :signed_in_json]

    post "/account/passkeys/options", PasskeyController, :register_options
    post "/account/passkeys", PasskeyController, :register
  end
end
