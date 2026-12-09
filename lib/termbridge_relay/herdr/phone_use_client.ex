defmodule TermbridgeRelay.Herdr.PhoneUseClient do
  @moduledoc """
  Client for remote AccessibilityService AX-tree phone control (`stream_open("phone-use")`)
  over the encrypted TermBridge Relay reverse host (`diag-android-*`).

  Used both as the standalone Elixir fallback when `CliDaemon` is not running and
  as the protocol helper for one-shot invocations.
  """

  alias TermbridgeRelay.Herdr.DiagClient
  alias TermbridgeRelay.Protocol.{Auth, Frame}
  alias TermbridgeRelay.Transport.RelayClient

  @default_timeout_ms 15_000

  def cli do
    _ = :io.setopts(:standard_io, encoding: :unicode)
    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:jason)
    {:ok, _} = Application.ensure_all_started(:msgpax)

    {relay_url, secret, tls_pin, discovery_url, discovery_token} = DiagClient.resolve_connection()
    host_id = System.get_env("TB_PHONE_HOST") || ""
    req_json = System.get_env("TB_PHONE_REQ") || ~s({"action":"status"})

    with {:ok, req} <- Jason.decode(req_json),
         true <- is_map(req),
         {:ok, %{host_id: target_id, data: data}} <-
           call(
             [
               relay_url: relay_url,
               discovery_url: discovery_url,
               discovery_token: discovery_token,
               secret: secret,
               tls_pin: tls_pin,
               host_id: host_id
             ],
             req
           ) do
      IO.puts(Jason.encode!(Map.put(data, "_host_id", target_id)))
    else
      {:error, reason} ->
        IO.puts(:stderr, "tb phone error: #{format_reason(reason)}")
        System.halt(1)

      _ ->
        IO.puts(:stderr, "tb phone error: invalid TB_PHONE_REQ JSON object")
        System.halt(1)
    end
  end

  @spec call(keyword(), map()) :: {:ok, %{host_id: String.t(), data: map()}} | {:error, String.t()}
  def call(opts, request) when is_list(opts) and is_map(request) do
    relay_url = Keyword.get(opts, :relay_url, "")
    discovery_url = Keyword.get(opts, :discovery_url, "")
    discovery_token = Keyword.get(opts, :discovery_token, "")
    secret = Keyword.get(opts, :secret, "")
    tls_pin = Keyword.get(opts, :tls_pin, "")
    requested_host = Keyword.get(opts, :host_id, "")
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    if relay_url == "" and discovery_url == "" do
      {:error, "missing relay URL (pass --relay or configure TermBridge Herdr.app)"}
    else
      conn = %{
        relay_url: relay_url,
        discovery_url: discovery_url,
        discovery_token: discovery_token,
        secret: secret,
        tls_pin: tls_pin
      }

      with {:ok, target_host} <- resolve_phone_host(conn, requested_host, timeout_ms),
           {:ok, data} <- call_host(conn, target_host, request, timeout_ms) do
        {:ok, %{host_id: target_host, data: data}}
      end
    end
  end

  defp resolve_phone_host(_conn, host_id, _timeout_ms)
       when is_binary(host_id) and host_id != "",
       do: {:ok, host_id}

  defp resolve_phone_host(conn, "", timeout_ms) do
    with {:ok, pid} <-
           RelayClient.start_link(
             owner: self(),
             relay_url: conn.relay_url,
             discovery_url: conn.discovery_url,
             discovery_token: conn.discovery_token,
             secret: conn.secret,
             tls_pin: conn.tls_pin,
             hello: %{
               "t" => "hello",
               "role" => "client",
               "hostId" => "",
               "name" => "TermBridge PhoneUse",
               "wantsHosts" => true,
               "wantsTopology" => false,
               "clientInstanceId" => Auth.random_uuid()
             },
             reconnect: false
           ) do
      try do
        deadline = System.monotonic_time(:millisecond) + timeout_ms

        with :ok <- await_connected(pid, deadline),
             {:ok, hosts} <- await_host_list(pid, deadline) do
          case Enum.find(hosts, fn h -> String.starts_with?(h["hostId"] || "", "diag-") end) do
            %{"hostId" => id} -> {:ok, id}
            nil -> {:error, "no online phone node (diag-*) found in this room"}
          end
        end
      after
        RelayClient.close(pid)
      end
    end
  end

  defp call_host(conn, host_id, request, timeout_ms) do
    with {:ok, pid} <-
           RelayClient.start_link(
             owner: self(),
             relay_url: conn.relay_url,
             discovery_url: conn.discovery_url,
             discovery_token: conn.discovery_token,
             secret: conn.secret,
             tls_pin: conn.tls_pin,
             hello: %{
               "t" => "hello",
               "role" => "client",
               "hostId" => host_id,
               "name" => "TermBridge PhoneUse",
               "wantsHosts" => true,
               "wantsTopology" => false,
               "clientInstanceId" => Auth.random_uuid()
             },
             reconnect: false
           ) do
      try do
        deadline = System.monotonic_time(:millisecond) + timeout_ms
        payload = Jason.encode!(request) <> "\n"

        with :ok <- await_connected(pid, deadline),
             {:ok, _hosts} <- await_host_list(pid, deadline),
             :ok <- RelayClient.send_binary(pid, Frame.encode_stream_open(1, "phone-use")),
             :ok <- await_stream_open_ok(pid, 1, deadline),
             :ok <- RelayClient.send_binary(pid, Frame.encode_stream_data(1, payload)),
             :ok <- RelayClient.send_binary(pid, Frame.encode_stream_half_close(1)),
             {:ok, line} <- await_stream_ndjson(pid, 1, deadline),
             {:ok, decoded} <- Jason.decode(line) do
          {:ok, decoded}
        end
      after
        RelayClient.close(pid)
      end
    end
  end

  defp await_connected(pid, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:relay_resolved, ^pid, _url} -> await_connected(pid, deadline)
      {:relay_connected, ^pid} -> :ok
      {:relay_disconnected, ^pid, reason} -> {:error, "relay disconnected: #{inspect(reason)}"}
    after
      remaining -> {:error, "timed out connecting to relay"}
    end
  end

  defp await_host_list(pid, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:relay_frame, ^pid, raw} ->
        case Frame.decode_frame(raw) do
          {:ok, {:control, %{"t" => "host_list_result", "hosts" => hosts}}} when is_list(hosts) ->
            {:ok, hosts}

          {:ok, {:control, %{"t" => "error", "message" => msg}}} ->
            {:error, msg}

          _ ->
            await_host_list(pid, deadline)
        end

      {:relay_disconnected, ^pid, reason} ->
        {:error, "relay closed: #{inspect(reason)}"}
    after
      remaining -> {:error, "timed out waiting for host list"}
    end
  end

  defp await_stream_open_ok(pid, stream_id, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:relay_frame, ^pid, raw} ->
        case Frame.decode_frame(raw) do
          {:ok, {:stream_open_ok, ^stream_id}} -> :ok
          {:ok, {:stream_error, ^stream_id, reason}} -> {:error, reason}
          _ -> await_stream_open_ok(pid, stream_id, deadline)
        end

      {:relay_disconnected, ^pid, reason} ->
        {:error, "relay disconnected: #{inspect(reason)}"}
    after
      remaining -> {:error, "timed out opening phone-use stream"}
    end
  end

  defp await_stream_ndjson(pid, stream_id, deadline, acc \\ <<>>) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:relay_frame, ^pid, raw} ->
        case Frame.decode_frame(raw) do
          {:ok, {:stream_data, ^stream_id, chunk}} ->
            next = acc <> chunk

            case :binary.split(next, "\n") do
              [line, _rest] when byte_size(line) > 0 ->
                {:ok, String.trim(line)}

              _ ->
                await_stream_ndjson(pid, stream_id, deadline, next)
            end

          {:ok, {:stream_half_close, ^stream_id}} ->
            finish_line(acc)

          {:ok, {:stream_close, ^stream_id}} ->
            finish_line(acc)

          {:ok, {:stream_error, ^stream_id, reason}} ->
            {:error, reason}

          _ ->
            await_stream_ndjson(pid, stream_id, deadline, acc)
        end

      {:relay_disconnected, ^pid, reason} ->
        {:error, "relay disconnected: #{inspect(reason)}"}
    after
      remaining -> {:error, "timed out waiting for phone-use response"}
    end
  end

  defp finish_line(acc) do
    trimmed = String.trim(acc)
    if trimmed != "", do: {:ok, trimmed}, else: {:error, "empty phone-use response"}
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
