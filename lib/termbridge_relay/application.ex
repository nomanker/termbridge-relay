defmodule TermbridgeRelay.Application do
  @moduledoc false

  use Application
  require Logger

  alias TermbridgeRelay.Config

  @impl true
  def start(_type, _args) do
    children =
      [
        {Registry, keys: :unique, name: TermbridgeRelay.RoomRegistry},
        {DynamicSupervisor, strategy: :one_for_one, name: TermbridgeRelay.RoomSupervisor},
        TermbridgeRelay.Tenants.Store
      ] ++ maybe_server_child()

    opts = [strategy: :one_for_one, name: TermbridgeRelay.Supervisor]
    result = Supervisor.start_link(children, opts)

    if Config.start_server?() do
      scheme = if Config.tls(), do: "wss", else: "ws"

      Logger.info(
        "[relay] listening on #{scheme}://#{Config.bind()}:#{Config.port()} " <>
          "(tenant_mode=#{Config.tenant_mode()}, private_root=#{Config.allow_private_root?()})"
      )
    end

    result
  end

  defp maybe_server_child do
    if Config.start_server?() do
      [bandit_spec()]
    else
      []
    end
  end

  @doc false
  def bandit_spec(overrides \\ []) do
    port = Keyword.get(overrides, :port, Config.port())
    ip = Keyword.get(overrides, :ip, Config.bind_ip())
    tls = Keyword.get(overrides, :tls, Config.tls())

    base_opts = [
      plug: TermbridgeRelay.Web.Router,
      port: port,
      ip: ip,
      startup_log: false
    ]

    opts =
      case tls do
        %{certfile: certfile, keyfile: keyfile} ->
          base_opts ++
            [
              scheme: :https,
              certfile: certfile,
              keyfile: keyfile
            ]

        _ ->
          base_opts ++ [scheme: :http]
      end

    {Bandit, opts}
  end
end
