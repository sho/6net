defmodule Sixnet.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    :ok = Sixnet.Overlay.ComputerRunners.load!()

    children = [
      SixnetWeb.Telemetry,
      Sixnet.Vault,
      Sixnet.Repo,
      {DNSCluster, query: Application.get_env(:sixnet, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Sixnet.PubSub},
      {Oban, Application.fetch_env!(:sixnet, Oban)},
      # Traffic: one process holds what has been reported and not yet
      # written; one per network, started on demand, holds its live bytes.
      Sixnet.Overlay.Traffic.Coverage,
      {Registry, keys: :unique, name: Sixnet.Overlay.Traffic.Registry},
      {DynamicSupervisor, name: Sixnet.Overlay.Traffic.Supervisor, strategy: :one_for_one},
      # Start a worker by calling: Sixnet.Worker.start_link(arg)
      # {Sixnet.Worker, arg},
      # Start to serve requests, typically the last entry
      SixnetWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Sixnet.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    SixnetWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
