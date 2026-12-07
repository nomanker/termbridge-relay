defmodule Mix.Tasks.Tb.Herdr do
  @moduledoc """
  Creates a local Unix Domain Socket tunneled over a Termbridge Relay to a remote
  `Herdr.HostBridge`, so native `herdr` on this machine attaches directly to the
  remote machine's Herdr server.

      mix tb.herdr --host mac-home --socket /tmp/mac-home.sock
      # In another terminal (or with HERDR_SOCKET_PATH):
      HERDR_SOCKET_PATH=/tmp/mac-home.sock herdr
  """

  use Mix.Task

  @shortdoc "Tunnel local Unix socket to a remote Herdr Host over Relay"

  @impl true
  def run(args) do
    {parsed, _rest, _invalid} =
      OptionParser.parse(args,
        strict: [
          relay: :string,
          secret: :string,
          pin: :string,
          host: :string,
          socket: :string
        ]
      )

    Application.put_env(:termbridge_relay, :start_server, false)
    Mix.Task.run("app.start")

    opts =
      [
        host_id: parsed[:host] || "",
        notify: self()
      ]
      |> maybe_put(:relay_url, parsed[:relay])
      |> maybe_put(:secret, parsed[:secret])
      |> maybe_put(:tls_pin, parsed[:pin])
      |> maybe_put(:socket_path, parsed[:socket])

    {:ok, pid} = TermbridgeRelay.Herdr.LocalProxy.start_link(opts)
    socket_path = TermbridgeRelay.Herdr.LocalProxy.socket_path(pid)

    receive do
      {:herdr_proxy_ready, ^pid, ^socket_path} ->
        IO.puts("Herdr tunnel ready!")
        IO.puts("Run native Herdr against the remote machine:")
        IO.puts("  HERDR_SOCKET_PATH=#{socket_path} herdr")
        IO.puts("  HERDR_SOCKET_PATH=#{socket_path} herdr status")

      {:herdr_proxy_error, ^pid, message} ->
        IO.puts(:stderr, "Relay rejected connection: #{message}")
        System.halt(1)
    after
      15_000 ->
        IO.puts(:stderr, "Timed out waiting for relay connection")
        System.halt(1)
    end

    Process.sleep(:infinity)
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, val), do: Keyword.put(opts, key, val)
end
