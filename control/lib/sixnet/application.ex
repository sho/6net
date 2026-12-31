defmodule Sixnet.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    :ok = SixnetWeb.Plugs.OverlayHeadRateLimit.prepare()
    :ok = Sixnet.Overlay.ComputerRunners.load!()
    :ok = Sixnet.Overlay.DerpRegions.load!()
    :ok = Sixnet.Overlay.DerpMetricsWorker.load!()

    opts = [strategy: :one_for_one, name: Sixnet.Supervisor]
    Supervisor.start_link(children(), opts)
  end

  @doc false
  # In the order they start. The check of kinds' names comes straight after
  # the repository it asks, and before whatever runs a job or takes a request.
  @spec children() :: [Supervisor.child_spec() | module() | {module(), term()}]
  def children do
    children = [
      SixnetWeb.Telemetry,
      Sixnet.Vault,
      Sixnet.Repo,
      Sixnet.Overlay.ServiceKinds.NameCheck,
      {DNSCluster, query: Application.get_env(:sixnet, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Sixnet.PubSub},
      {Oban, Application.fetch_env!(:sixnet, Oban)},
      Sixnet.Overlay.LeftOut,
      # Traffic: one process holds what has been reported and not yet
      # written; one per network, started on demand, holds its live bytes.
      Sixnet.Overlay.Traffic.Coverage,
      {Registry, keys: :unique, name: Sixnet.Overlay.Traffic.Registry},
      {DynamicSupervisor, name: Sixnet.Overlay.Traffic.Supervisor, strategy: :one_for_one},
      # One token-bucket process per rate-limited endpoint.
      SixnetWeb.ApiRateLimiter,
      SixnetWeb.NodeRevokeRateLimiter,
      SixnetWeb.OverlayHeadRateLimiter,
      SixnetWeb.OverlayHeadRefusalRateLimiter,
      SixnetWeb.OverlayDerpRateLimiter,
      SixnetWeb.OverlayDerpRefusalRateLimiter,
      SixnetWeb.OverlayRefusalsRateLimiter,
      SixnetWeb.OverlayTrafficRateLimiter,
      SixnetWeb.Endpoint
    ]

    maybe_add_overlay_listener(children)
  end

  # The listener nodes reach over the network. Off unless a deployment turns
  # it on; `Sixnet.Overlay.Listener` raises if started while disabled, so the
  # question is asked here alone.
  defp maybe_add_overlay_listener(children) do
    if Application.get_env(:sixnet, :overlay, [])[:enabled] do
      children ++ [Sixnet.Overlay.Listener]
    else
      children
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    SixnetWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
