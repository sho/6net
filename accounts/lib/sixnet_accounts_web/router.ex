defmodule SixnetAccountsWeb.Router do
  use SixnetAccountsWeb, :router

  # Our own files only, forms to ourselves only, and no framing.
  @content_security_policy "default-src 'none'; script-src 'self'; style-src 'self'; " <>
                             "img-src 'self'; form-action 'self'; base-uri 'none'; " <>
                             "frame-ancestors 'none'"

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery

    plug :put_secure_browser_headers, %{
      "content-security-policy" => @content_security_policy,
      "referrer-policy" => "same-origin",
      "cache-control" => "no-store"
    }

    plug :put_root_layout, html: {SixnetAccountsWeb.Layouts, :root}
    plug SixnetAccountsWeb.SignedIn
  end

  pipeline :signed_in do
    plug SixnetAccountsWeb.SignedIn, :required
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
    post "/logout", LoginController, :sign_out
  end

  scope "/", SixnetAccountsWeb do
    pipe_through [:browser, :signed_in]

    get "/", HomeController, :show
    get "/account", AccountController, :show
    post "/logout/everywhere", LoginController, :sign_out_everywhere
  end
end
