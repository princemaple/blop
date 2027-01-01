defmodule Preview.MixProject do
  use Mix.Project

  def project do
    [
      app: :preview,
      version: "0.0.0",
      elixir: "~> 1.17",
      # Blop.Mailbox implements Inspect, and is recompiled while the app runs
      consolidate_protocols: false,
      deps: deps(),
      listeners: [Phoenix.CodeReloader]
    ]
  end

  def application do
    [mod: {Preview.Application, []}, extra_applications: [:logger, :ssl]]
  end

  defp deps do
    [
      {:blop, path: ".."},
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.2"},
      {:heroicons, "~> 0.5"},
      {:bandit, "~> 1.5"},
      {:jason, "~> 1.4"}
    ]
  end
end
