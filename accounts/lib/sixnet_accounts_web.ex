defmodule SixnetAccountsWeb do
  @moduledoc """
  What the web modules share.

      use SixnetAccountsWeb, :controller
      use SixnetAccountsWeb, :html
  """

  def static_paths,
    do: ~w(app.css favicon.svg ui.js login_email.js invite_link.js passkeys.js robots.txt)

  def router do
    quote do
      use Phoenix.Router, helpers: false

      import Plug.Conn
      import Phoenix.Controller
    end
  end

  def controller do
    quote do
      use Phoenix.Controller, formats: [:html, :json]

      import Plug.Conn

      unquote(verified_routes())
    end
  end

  def html do
    quote do
      import Phoenix.Template, only: [embed_templates: 1]
      import Phoenix.Controller, only: [get_csrf_token: 0]
      import SixnetAccountsWeb.UI

      unquote(verified_routes())
    end
  end

  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: SixnetAccountsWeb.Endpoint,
        router: SixnetAccountsWeb.Router,
        statics: SixnetAccountsWeb.static_paths()
    end
  end

  defmacro __using__(which) when is_atom(which), do: apply(__MODULE__, which, [])
end
