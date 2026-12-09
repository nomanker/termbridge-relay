defmodule TermbridgeRelay.Herdr.DiagClient do
  @moduledoc """
  One-shot read-only client that queries an online mobile diagnostic node
  (`diag-*`) over the Relay `stream_open("diag")` channel to retrieve sanitized
  app status and recent logs — works across NAT / 5G without ADB.
  """

  alias TermbridgeRelay.Protocol.{Auth, Frame}
  alias TermbridgeRelay.Transport.RelayClient

  @default_timeout_ms 12_000

  def cli do
    _ = :io.setopts(:standard_io, encoding: :unicode)
    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:jason)
    {:ok, _} = Application.ensure_all_started(:msgpax)

    {relay_url, secret, tls_pin, discovery_url, discovery_token} = resolve_connection()

    host_id = System.get_env("TB_DIAG_HOST") || ""
    raw_json? = System.get_env("TB_DIAG_JSON") == "1"

    case fetch(
           relay_url: relay_url,
           discovery_url: discovery_url,
           discovery_token: discovery_token,
           secret: secret,
           tls_pin: tls_pin,
           host_id: host_id
         ) do
      {:ok, %{host_id: target_id, data: data}} ->
        if raw_json? do
          IO.puts(Jason.encode!(Map.put(data, "host_id", target_id)))
        else
          print_pretty(target_id, data)
        end

      {:error, reason} ->
        IO.puts(:stderr, "tb-diag error: #{reason}")
        System.halt(1)
    end
  end

  @spec fetch(keyword()) :: {:ok, %{host_id: String.t(), data: map()}} | {:error, String.t()}
  def fetch(opts) do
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

      with {:ok, target_host} <- resolve_diag_host(conn, requested_host, timeout_ms),
           {:ok, data} <- fetch_from_host(conn, target_host, timeout_ms) do
        {:ok, %{host_id: target_host, data: data}}
      end
    end
  end

  defp resolve_diag_host(_conn, host_id, _timeout_ms)
       when is_binary(host_id) and host_id != "",
       do: {:ok, host_id}

  defp resolve_diag_host(conn, "", timeout_ms) do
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
               "name" => "TermBridge Diag",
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
            nil -> {:error, "no online phone diagnostic node (diag-*) found in this room"}
          end
        end
      after
        RelayClient.close(pid)
      end
    end
  end

  defp fetch_from_host(conn, host_id, timeout_ms) do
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
               "name" => "TermBridge Diag",
               "wantsHosts" => true,
               "wantsTopology" => false,
               "clientInstanceId" => Auth.random_uuid()
             },
             reconnect: false
           ) do
      try do
        deadline = System.monotonic_time(:millisecond) + timeout_ms

        with :ok <- await_connected(pid, deadline),
             {:ok, _hosts} <- await_host_list(pid, deadline),
             :ok <- RelayClient.send_binary(pid, Frame.encode_stream_open(1, "diag")),
             :ok <- await_stream_open_ok(pid, 1, deadline),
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
      remaining -> {:error, "timed out opening diag stream"}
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
      remaining -> {:error, "timed out waiting for diag payload"}
    end
  end

  defp finish_line(acc) do
    trimmed = String.trim(acc)
    if trimmed != "", do: {:ok, trimmed}, else: {:error, "empty diag response"}
  end

  @doc false
  def resolve_connection do
    env_url = System.get_env("RELAY_URL") || ""
    env_secret = System.get_env("TB_SECRET") || ""
    env_pin = System.get_env("TB_TLS_PIN") || ""
    env_disc = System.get_env("TB_DISCOVERY_URL") || ""
    env_token = System.get_env("TB_DISCOVERY_TOKEN") || ""

    if env_url != "" or env_disc != "" do
      {env_url, env_secret, env_pin, env_disc, env_token}
    else
      case read_macos_app_defaults() do
        {:ok, cfg} -> cfg
        :error -> {"", "", "", "", ""}
      end
    end
  end

  defp read_macos_app_defaults do
    read_macos_store_v2() || read_macos_config_v1() || :error
  end

  defp read_macos_store_v2 do
    with {:ok, map} <- read_defaults_json("termbridge_herdr_store_v2"),
         profiles when is_list(profiles) <- map["profiles"],
         active_id <- map["activeProfileID"],
         active when is_map(active) <-
           Enum.find(profiles, &(&1["id"] == active_id)) || List.first(profiles) do
      {:ok,
       {
         active["relayURL"] || "",
         active["secret"] || "",
         active["tlsPin"] || "",
         active["discoveryURL"] || "",
         active["discoveryToken"] || ""
       }}
    else
      _ -> nil
    end
  end

  defp read_macos_config_v1 do
    with {:ok, map} <- read_defaults_json("termbridge_herdr_config_v1") do
      {:ok, {map["relayURL"] || "", map["secret"] || "", map["tlsPin"] || "", "", ""}}
    else
      _ -> nil
    end
  end

  defp read_defaults_json(key) do
    read_via_plutil(key) || read_via_defaults_cmd(key) || :error
  end

  defp read_via_plutil(key) do
    plist = Path.expand("~/Library/Preferences/dev.termbridge.herdr-menu.plist")

    with true <- File.exists?(plist),
         {b64, 0} <- System.cmd("plutil", ["-extract", key, "raw", plist], stderr_to_stdout: true),
         {:ok, json_bin} <- Base.decode64(String.trim(b64)),
         {:ok, map} <- Jason.decode(json_bin) do
      {:ok, map}
    else
      _ -> nil
    end
  end

  defp read_via_defaults_cmd(key) do
    with {raw_out, 0} <-
           System.cmd("defaults", ["read", "dev.termbridge.herdr-menu", key],
             stderr_to_stdout: true
           ),
         cleaned <- extract_defaults_hex(raw_out),
         {:ok, json_bin} <- Base.decode16(cleaned, case: :mixed),
         {:ok, map} <- Jason.decode(json_bin) do
      {:ok, map}
    else
      _ -> nil
    end
  end

  defp extract_defaults_hex(raw_out) do
    hex_part =
      case Regex.run(~r/bytes\s*=\s*0x([0-9a-fA-F\s]+)/, raw_out) do
        [_, captured] -> captured
        _ -> raw_out
      end

    String.replace(hex_part, ~r/[^0-9a-fA-F]/, "")
  end

  defp print_pretty(host_id, data) do
    IO.puts("=== Remote Phone Diagnostics (#{host_id}) ===")
    IO.puts("App:     v#{data["appVersion"]} (code #{data["versionCode"]})")
    IO.puts("Device:  #{data["device"]} (Android API #{data["androidSdk"]})")
    IO.puts("Uptime:  #{data["uptimeSec"]}s")
    IO.puts("State:   #{Jason.encode!(data["state"] || %{})}")

    if is_binary(data["lastCrash"]) and data["lastCrash"] != "" do
      IO.puts("LastCrash:\n#{data["lastCrash"]}")
    end

    logs = data["logs"] || []
    IO.puts("--- Recent Logs (#{length(logs)}) ---")

    Enum.each(logs, fn entry ->
      IO.puts("#{entry["time"]} [#{entry["level"]}/#{entry["tag"]}] #{entry["msg"]}")
    end)
  end
end
