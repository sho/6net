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
    # The bearer check comes first, with its own bucket for refusals. The
    # head's bucket is spent by calls that pass it.
    plug SixnetWeb.Plugs.OverlayHeadAuth
    plug SixnetWeb.Plugs.OverlayHeadRateLimit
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

  # The control API: a tenant's own system, with its credential.
  pipeline :tenant do
    plug :accepts, ["json"]
    plug SixnetWeb.Plugs.TenantAuth
  end

  scope "/api/v1", SixnetWeb.Api do
    pipe_through :tenant

    put "/networks/:network_id", RosterController, :put_network
    get "/networks/:network_id", RosterController, :show_network
    put "/networks/:network_id/closure", RosterController, :close_network
    delete "/networks/:network_id/closure", RosterController, :reopen_network
    put "/networks/:network_id/device-approval", RosterController, :ask_for_approval

    delete "/networks/:network_id/device-approval",
           RosterController,
           :stop_asking_for_approval

    get "/networks/:network_id/waiting", RosterController, :list_waiting
    get "/networks/:network_id/removed", RosterController, :list_removed

    put "/people/:person_id", RosterController, :put_person
    delete "/people/:person_id", RosterController, :remove_person
    get "/people/:person_id/absences", RosterController, :list_absences

    put "/networks/:network_id/members/:person_id", RosterController, :add_member
    delete "/networks/:network_id/members/:person_id", RosterController, :end_member

    put "/networks/:network_id/subjects/:subject_id", RosterController, :put_subject
    delete "/networks/:network_id/subjects/:subject_id", RosterController, :remove_subject

    post "/networks/:network_id/subjects/:subject_id/enrollments",
         RosterController,
         :enroll_machine

    post "/networks/:network_id/members/:person_id/enrollments", RosterController, :enroll_person

    post "/networks/:network_id/computers/:computer_id/enrollments",
         RosterController,
         :enroll_computer

    delete "/networks/:network_id/computers/:computer_id/nodes",
           RosterController,
           :revoke_computer_nodes

    get "/networks/:network_id/subjects/:subject_id/presence", RosterController, :presence

    get "/networks/:network_id/nodes", RosterController, :list_nodes
    delete "/networks/:network_id/nodes/:node_id", RosterController, :revoke_node
    put "/networks/:network_id/nodes/:node_id/place", RosterController, :put_place
    delete "/networks/:network_id/nodes/:node_id/place", RosterController, :end_place
    put "/networks/:network_id/nodes/:node_id/absence", RosterController, :put_absence
    delete "/networks/:network_id/nodes/:node_id/absence", RosterController, :end_absence

    put "/networks/:network_id/nodes/:node_id/services/:port", PolicyController, :put_service
    get "/networks/:network_id/services", PolicyController, :list_services
    get "/networks/:network_id/services/:service_id", PolicyController, :show_service
    put "/networks/:network_id/services/:service_id/approval", PolicyController, :approve_service
    delete "/networks/:network_id/services/:service_id", PolicyController, :remove_service

    get "/networks/:network_id/services/:service_id/lease-request",
        PolicyController,
        :lease_request

    put "/networks/:network_id/site-runtime", PolicyController, :place_site_runtime
    get "/networks/:network_id/site-runtime", PolicyController, :show_site_runtime

    get "/networks/:network_id/reach", PolicyController, :list_reach
    post "/networks/:network_id/reach", PolicyController, :grant_reach
    get "/networks/:network_id/reach/:reach_id", PolicyController, :show_reach
    delete "/networks/:network_id/reach/:reach_id", PolicyController, :revoke_reach
    put "/networks/:network_id/reach/:reach_id/expiry", PolicyController, :expire_reach

    get "/networks/:network_id/refusals", PolicyController, :list_refusals
    get "/networks/:network_id/refusals/:refusal_id", PolicyController, :show_refusal
    post "/networks/:network_id/refusals/:refusal_id/allow", PolicyController, :allow_refusal
    put "/networks/:network_id/refusals/:refusal_id/mute", PolicyController, :mute_refusal
    delete "/networks/:network_id/refusals/:refusal_id/mute", PolicyController, :unmute_refusal

    get "/networks/:network_id/exits", PolicyController, :list_exits
    put "/networks/:network_id/exit", PolicyController, :select_exit
    delete "/networks/:network_id/exit", PolicyController, :clear_exit
    put "/networks/:network_id/exit/allowed-hosts", PolicyController, :allow_hosts

    get "/networks/:network_id/policy", PolicyController, :show_policy
    put "/networks/:network_id/policy", PolicyController, :put_policy
    delete "/networks/:network_id/policy", PolicyController, :delete_policy
    post "/networks/:network_id/policy/validate", PolicyController, :validate_policy

    put "/networks/:network_id/nodes/:node_id/tags", PolicyController, :set_node_tags

    get "/networks/:network_id/links", PolicyController, :list_links
    post "/networks/:network_id/links", PolicyController, :offer_link
    post "/networks/:network_id/links/accept", PolicyController, :accept_link
    delete "/networks/:network_id/links/:link_id", PolicyController, :revoke_link

    get "/networks/:network_id/nodes/:node_id", InspectionController, :show_node
    get "/networks/:network_id/nodes/:node_id/world", InspectionController, :world
    get "/networks/:network_id/map", InspectionController, :map
    get "/networks/:network_id/health", InspectionController, :health
    get "/networks/:network_id/traffic", InspectionController, :traffic
    get "/networks/:network_id/timeline", InspectionController, :timeline
    get "/networks/:network_id/check", InspectionController, :check

    get "/node-settings", NodeController, :settings
    get "/nodes/:node_id", NodeController, :show
    delete "/nodes/:node_id", NodeController, :release
    put "/nodes/:node_id/claim-expiry", NodeController, :set_claim_expiry
    # These two are sent a node's credential.
    post "/nodes/:node_id/verify-credential", NodeController, :verify_credential, log: false
    post "/nodes/:node_id/verify-released", NodeController, :verify_released, log: false
    get "/enrollments/:enrollment_id", NodeController, :show_enrollment
    delete "/enrollments/:enrollment_id", NodeController, :cancel_enrollment
    get "/resolve", NodeController, :resolve

    get "/events", EventsController, :index
  end

  # A tenant's own kinds of service, where a deployment has turned them on.
  # Where it has not, the first plug answers as no route would.
  pipeline :tenant_kinds do
    plug SixnetWeb.Plugs.ServiceKindsEnabled
    plug :accepts, ["json"]
    plug SixnetWeb.Plugs.TenantAuth
  end

  scope "/api/v1", SixnetWeb.Api do
    pipe_through :tenant_kinds

    get "/service-kinds", ServiceKindController, :index
    get "/service-kinds/:name", ServiceKindController, :show
    put "/service-kinds/:name", ServiceKindController, :put
    delete "/service-kinds/:name", ServiceKindController, :retire
  end

  # One response that goes on until the caller leaves, so it is asked for as
  # the event stream it is.
  pipeline :tenant_stream do
    plug :accepts, ["event-stream", "json"]
    plug SixnetWeb.Plugs.TenantAuth
  end

  scope "/api/v1", SixnetWeb.Api do
    pipe_through :tenant_stream

    get "/networks/:network_id/traffic/live", LiveTrafficController, :stream
  end
end
