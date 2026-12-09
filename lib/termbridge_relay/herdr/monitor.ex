defmodule TermbridgeRelay.Herdr.Monitor do
  @moduledoc """
  Lightweight read-only relay monitor that subscribes to `host_list_result` and
  `relay_topology` and emits newline-delimited JSON events to stdout (or an
  optional `:notify` pid for tests).

  Used by the macOS SwiftUI menu bar app to show live connection state and the
  list of online remote Hosts without duplicating wire protocol code in Swift.
  """

  use GenServer

  alias TermbridgeRelay.Protocol.{Auth, Frame}
  alias TermbridgeRelay.Redaction
  alias TermbridgeRelay.Settings
  alias TermbridgeRelay.Transport.RelayClient

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    _ = :io.setopts(:standard_io, encoding: :unicode)
    relay_url = Settings.resolve_relay_url(opts)
    secret = Settings.resolve_secret(opts)
    tls_pin = Settings.resolve_tls_pin(opts)
    discovery_url = Settings.resolve_discovery_url(opts)
    discovery_token = Settings.resolve_discovery_token(opts)
    notify = Keyword.get(opts, :notify)
    emit_stdout? = Keyword.get(opts, :emit_stdout, is_nil(notify))

    hello = %{
      "t" => "hello",
      "role" => "client",
      "hostId" => "",
      "name" => Keyword.get(opts, :client_name, "TermBridge Menu"),
      "wantsHosts" => true,
      "wantsTopology" => true,
      "clientInstanceId" => Auth.random_uuid()
    }

    state = %{
      relay_url: relay_url,
      resolved_url: relay_url,
      relay_pid: nil,
      notify: notify,
      emit_stdout?: emit_stdout?,
      relay_name: nil,
      hosts: []
    }

    emit(state, %{"event" => "connecting", "relayUrl" => relay_url})

    {:ok, relay_pid} =
      RelayClient.start_link(
        relay_url: relay_url,
        discovery_url: discovery_url,
        discovery_token: discovery_token,
        secret: secret,
        tls_pin: tls_pin,
        hello: hello,
        owner: self(),
        reconnect: Keyword.get(opts, :reconnect, true),
        reconnect_ms: Keyword.get(opts, :reconnect_ms, 800)
      )

    {:ok, %{state | relay_pid: relay_pid}}
  end

  @impl true
  def handle_info({:relay_resolved, pid, resolved_url}, %{relay_pid: pid} = state) do
    emit(state, %{"event" => "resolved", "relayUrl" => resolved_url})
    {:noreply, %{state | resolved_url: resolved_url}}
  end

  def handle_info({:relay_connected, pid}, %{relay_pid: pid} = state) do
    emit(state, %{"event" => "connected", "relayUrl" => state.resolved_url})
    {:noreply, state}
  end

  def handle_info({:relay_disconnected, pid, reason}, %{relay_pid: pid} = state) do
    emit(state, %{
      "event" => "disconnected",
      "reason" => format_reason(reason)
    })

    {:noreply, %{state | hosts: []}}
  end

  def handle_info({:relay_frame, pid, raw}, %{relay_pid: pid} = state) do
    case Frame.decode_frame(raw) do
      {:ok, {:control, %{"t" => "host_list_result", "hosts" => hosts}}} when is_list(hosts) ->
        normalized =
          hosts
          |> Enum.map(fn h ->
            %{"hostId" => h["hostId"] || "", "name" => h["name"] || h["hostId"] || ""}
          end)
          |> Enum.sort_by(& &1["hostId"])

        emit(state, %{
          "event" => "hosts",
          "hosts" => normalized,
          "relayName" => state.relay_name
        })

        {:noreply, %{state | hosts: normalized}}

      {:ok, {:control, %{"t" => "relay_topology", "nodes" => nodes}}} when is_list(nodes) ->
        relay_name =
          case Enum.find(nodes, &(&1["role"] == "relay")) do
            %{"name" => name} when is_binary(name) -> name
            _ -> state.relay_name
          end

        if relay_name != state.relay_name do
          emit(state, %{
            "event" => "hosts",
            "hosts" => state.hosts,
            "relayName" => relay_name
          })
        end

        {:noreply, %{state | relay_name: relay_name}}

      {:ok, {:control, %{"t" => "error", "message" => msg}}} ->
        emit(state, %{"event" => "error", "message" => msg})
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, &Redaction.redact_state/1)
  end

  @impl true
  def terminate(_reason, state) do
    if state.relay_pid, do: RelayClient.close(state.relay_pid)
    :ok
  end

  defp emit(state, payload) do
    if state.notify, do: send(state.notify, {:monitor_event, payload})
    if state.emit_stdout?, do: IO.puts(Jason.encode!(payload))
  end

  defp format_reason({:remote_close, code, reason}), do: "closed (#{code}): #{reason}"
  defp format_reason({:relay_error, msg}), do: msg
  defp format_reason({:tls_pin_mismatch, _}), do: "TLS certificate fingerprint mismatch"
  defp format_reason({:http_upgrade_failed, status, body}), do: "HTTP #{status}: #{String.trim(body)}"
  defp format_reason({:discovery_http_error, status}), do: "动态地址查询失败 (HTTP #{status})"
  defp format_reason({:discovery_request_failed, r}), do: "无法访问动态地址服务 (#{inspect(r)})"
  defp format_reason(:discovery_missing_ip), do: "动态地址响应中未找到 IP 或地址"
  defp format_reason(:discovery_unparseable_response), do: "无法解析动态地址响应"
  defp format_reason(:invalid_discovery_url), do: "动态地址查询 URL 无效"
  defp format_reason(:secret_required), do: "relay requires a password/secret"
  defp format_reason(other), do: inspect(other)
end
