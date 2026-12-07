defmodule Mix.Tasks.Tb.Host do
  @moduledoc """
  Runs an Elixir Host bridge exposing the local Herdr Unix socket over a Termbridge Relay.

  Reads defaults from CLI flags > env vars (`RELAY_URL`, `TB_SECRET`, `TB_TLS_PIN`,
  `TB_HOST_ID`, `TB_HOST_NAME`, `TB_HERDR_SOCKET`) > `~/.termbridge/settings.json`.

      mix tb.host --host-id mac-home --name "Home Mac"
      mix tb.host --relay wss://example.com:8001/r/<roomId> --secret <secret> --pin <sha256>
  """

  use Mix.Task

  @shortdoc "Expose local Herdr socket over a Termbridge Relay"

  @impl true
  def run(args) do
    {parsed, _rest, _invalid} =
      OptionParser.parse(args,
        strict: [
          relay: :string,
          secret: :string,
          pin: :string,
          host_id: :string,
          name: :string,
          socket: :string
        ]
      )

    # Do not start the local Bandit relay server when running as a Host.
    Application.put_env(:termbridge_relay, :start_server, false)
    Mix.Task.run("app.start")

    opts =
      []
      |> maybe_put(:relay_url, parsed[:relay])
      |> maybe_put(:secret, parsed[:secret])
      |> maybe_put(:tls_pin, parsed[:pin])
      |> maybe_put(:host_id, parsed[:host_id])
      |> maybe_put(:host_name, parsed[:name])
      |> maybe_put(:herdr_socket, parsed[:socket])
      |> Keyword.put(:notify, self())

    {:ok, pid} = TermbridgeRelay.Herdr.HostBridge.start_link(opts)
    status = TermbridgeRelay.Herdr.HostBridge.status(pid)

    IO.puts("Connecting Herdr Host (#{status.host_id}) -> #{status.relay_url}")
    IO.puts("Local Herdr socket: #{status.herdr_socket}")

    receive do
      {:herdr_host_ready, ^pid, host_id} ->
        IO.puts("Online! On another machine run:")
        IO.puts("  mix tb.herdr --host #{host_id}")
    after
      15_000 ->
        IO.puts("Still connecting (auto-reconnect active)...")
    end

    Process.sleep(:infinity)
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, val), do: Keyword.put(opts, key, val)
end
