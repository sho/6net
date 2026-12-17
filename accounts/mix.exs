defmodule SixnetAccounts.MixProject do
  use Mix.Project

  def project do
    [
      app: :sixnet_accounts,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      listeners: [Phoenix.CodeReloader]
    ]
  end

  def application do
    [
      mod: {SixnetAccounts.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # No path dependency, ever: this service shares no code with control/.
  # test/architecture/boundary_test.exs fails if one appears.
  defp deps do
    [
      {:phoenix, "~> 1.8.14"},
      {:phoenix_html, "~> 4.4"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, ">= 0.0.0"},
      {:jason, "~> 1.2"},
      {:bandit, "~> 1.5"},
      {:uuidv7, "~> 1.0"},
      {:oban, "~> 2.24"},
      {:req, "~> 0.7"},
      {:swoosh, "~> 1.31"},
      {:gen_smtp, "~> 1.3"},
      {:idna, "~> 8.0"},
      {:wax_, "~> 0.7.2"}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "test"]
    ]
  end
end
