defmodule ModBoss.MixProject do
  use Mix.Project

  @source_url "https://github.com/goodpixel/modboss"
  @version "0.2.0"

  def project do
    [
      app: :modboss,
      version: @version,
      elixir: "~> 1.16",
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        check_plt: true
      ],
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      description: description(),
      deps: deps(),
      docs: docs(),
      package: package()
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:telemetry, "~> 1.0", optional: true},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false, warn_if_outdated: true}
    ]
  end

  defp description do
    "Modbus schema mapping with automatic encoding/decoding."
  end

  defp docs do
    [
      main: "readme",
      logo: "assets/boss-t.png",
      extra_section: "GUIDES",
      extras: [
        "CHANGELOG.md",
        "README.md": [title: "Overview"]
      ],
      skip_undefined_reference_warnings_on: ["CHANGELOG.md"],
      assets: %{"assets" => "assets"},
      source_url: @source_url,
      source_ref: "v#{@version}"
    ]
  end

  def package do
    [
      maintainers: ["Ben Coppock"],
      licenses: ["MIT"],
      links: %{"GitHub" => "https://github.com/goodpixel/modboss"}
    ]
  end
end
