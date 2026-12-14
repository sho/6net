defmodule SixnetWeb.Router do
  use SixnetWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :node_self_revoke do
    plug :accepts, ["json"]
  end

  # The head is not a browser, holds no session and belongs to no network.
  pipeline :overlay_head do
    plug :accepts, ["json", "event-stream"]
    # Before the secret comparison, so an unauthenticated flood cannot make
    # the app do the expensive half as fast as it can send.
    plug SixnetWeb.Plugs.OverlayHeadRateLimit
    plug SixnetWeb.Plugs.OverlayHeadAuth
  end

  # The relay's admission calls. The bearer check comes first, with its own
  # bucket for refusals, so the relay's budget is spent only by the relay.
  pipeline :overlay_derp do
    plug SixnetWeb.Plugs.OverlayDerpAuth
    plug SixnetWeb.Plugs.OverlayDerpRateLimit
  end

  scope "/", SixnetWeb do
    pipe_through :api
    get "/healthz", HealthController, :show, log: false
  end

  scope "/overlay/self", SixnetWeb do
    pipe_through :node_self_revoke
    post "/revoke", NodeRevokeController, :revoke, log: false
  end

  scope "/overlay/head", SixnetWeb.Overlay do
    pipe_through :overlay_head

    get "/world/:head_node_id", HeadController, :world
    get "/changes", HeadController, :changes
    post "/register", HeadController, :register
    post "/rotate", HeadController, :rotate
  end

  scope "/overlay/derp", SixnetWeb.Overlay do
    pipe_through :overlay_derp

    post "/authorize", DerpController, :authorize
    get "/revocations", DerpController, :revocations
    get "/reconcile", DerpController, :reconcile
  end

  scope "/api", SixnetWeb do
    pipe_through :api
  end
end
