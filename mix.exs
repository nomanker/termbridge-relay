defmodule TermbridgeRelay.MixProject do
  use Mix.Project

  def project do
    [
      app: :termbridge_relay,
      version: "0.1.0",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [
        termbridge_relay: [
          include_executables_for: [:unix]
        ]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :ssl],
      mod: {TermbridgeRelay.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:bandit, "~> 1.6"},
      {:plug, "~> 1.16"},
      {:websock_adapter, "~> 0.5"},
      {:msgpax, "~> 2.4"},
      {:jason, "~> 1.4"},
      {:telemetry, "~> 1.3"},
      {:mint_web_socket, "~> 1.0", only: :test}
    ]
  end
end
