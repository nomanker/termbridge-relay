defmodule TermbridgeRelay.Transport.RelayClient do
  @moduledoc """
  Outbound RFC 6455 WebSocket client for connecting Elixir Hosts and Clients
  to a Termbridge Relay (`ws://` or `wss://`).

  Supports:
    * Self-signed `wss://` with SHA-256 certificate fingerprint pinning (`tls_pin`)
    * Public CA verification for standard `wss://` endpoints
    * Multi-tenant `/r/<64-hex-roomId>` automatic `X-Termbridge-Room-Key` header
    * Termbridge `auth_challenge` -> `auth_response` (HMAC-SHA256) + `hello` handshake
    * Automatic WebSocket `ping` -> `pong` keepalive and optional reconnect backoff
  """

  use GenServer
  require Logger

  alias TermbridgeRelay.Protocol.{Auth, Frame}
  alias TermbridgeRelay.Redaction
  alias TermbridgeRelay.Transport.EndpointResolver

  @room_path_regex ~r/\A\/r\/[a-f0-9]{64}\z/i
  @connect_timeout_ms 10_000

  # --- Public API ---

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @spec send_binary(pid(), binary()) :: :ok
  def send_binary(pid, data) when is_pid(pid) and is_binary(data) do
    GenServer.cast(pid, {:send_binary, data})
  end

  @spec close(pid()) :: :ok
  def close(pid) when is_pid(pid) do
    GenServer.call(pid, :close, 3_000)
  catch
    :exit, _ -> :ok
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(opts) do
    relay_url = Keyword.get(opts, :relay_url, "")
    discovery_url = Keyword.get(opts, :discovery_url)
    discovery_token = Keyword.get(opts, :discovery_token)
    hello = Keyword.fetch!(opts, :hello)
    owner = Keyword.fetch!(opts, :owner)
    secret = Keyword.get(opts, :secret)
    tls_pin = Keyword.get(opts, :tls_pin)
    reconnect? = Keyword.get(opts, :reconnect, true)
    reconnect_ms = Keyword.get(opts, :reconnect_ms, 2_000)

    state = %{
      relay_url: relay_url,
      resolved_url: relay_url,
      discovery_url: discovery_url,
      discovery_token: discovery_token,
      hello: hello,
      role: hello["role"],
      owner: owner,
      secret: secret,
      tls_pin: tls_pin,
      reconnect?: reconnect?,
      reconnect_ms: reconnect_ms,
      transport: nil,
      socket: nil,
      ws: nil,
      phase: :disconnected,
      reconnect_timer: nil
    }

    send(self(), :connect)
    {:ok, state}
  end

  @impl true
  def handle_call(:close, _from, state) do
    state = disconnect_socket(state, :normal)
    {:stop, :normal, :ok, state}
  end

  @impl true
  def handle_cast({:send_binary, data}, %{phase: :ready} = state) do
    case push_ws_frame(state, {:binary, data}) do
      {:ok, state} -> {:noreply, state}
      {:error, reason, state} -> {:noreply, handle_disconnect(state, reason)}
    end
  end

  def handle_cast({:send_binary, _data}, state) do
    {:noreply, state}
  end

  @impl true
  def handle_info(:connect, state) do
    state = %{state | reconnect_timer: nil}

    with {:ok, target_url} <-
           EndpointResolver.resolve(
             state.relay_url,
             discovery_url: state.discovery_url,
             discovery_token: state.discovery_token
           ),
         state <- %{state | resolved_url: target_url},
         {:ok, transport, socket, ws, initial_frames} <- open_and_upgrade(state, target_url) do
      if is_binary(state.discovery_url) and state.discovery_url != "" do
        send(state.owner, {:relay_resolved, self(), target_url})
      end

      state = %{
        state
        | transport: transport,
          socket: socket,
          ws: ws,
          phase: :await_challenge
      }

      case process_frames(initial_frames, state) do
        {:ok, state} ->
          case set_active_once(state.transport, state.socket) do
            :ok -> {:noreply, state}
            {:error, reason} -> {:noreply, handle_disconnect(state, reason)}
          end

        {:disconnect, reason, state} ->
          {:noreply, handle_disconnect(state, reason)}
      end
    else
      {:error, reason} ->
        Logger.warning(
          "[relay_client] connect failed (#{Redaction.redact_url(state.resolved_url)}): #{inspect(reason)}"
        )

        {:noreply, handle_disconnect(state, reason, true)}
    end
  end

  def handle_info({tag, socket, chunk}, %{socket: socket} = state)
      when tag in [:tcp, :ssl] do
    case Mint.WebSocket.decode(state.ws, chunk) do
      {:ok, ws, frames} ->
        state = %{state | ws: ws}

        case process_frames(frames, state) do
          {:ok, state} ->
            case set_active_once(state.transport, state.socket) do
              :ok -> {:noreply, state}
              {:error, reason} -> {:noreply, handle_disconnect(state, reason)}
            end

          {:disconnect, reason, state} ->
            {:noreply, handle_disconnect(state, reason)}
        end

      {:error, _ws, reason} ->
        {:noreply, handle_disconnect(state, {:ws_decode, reason})}
    end
  end

  def handle_info({tag, socket}, %{socket: socket} = state)
      when tag in [:tcp_closed, :ssl_closed] do
    {:noreply, handle_disconnect(state, :closed)}
  end

  def handle_info({tag, socket, reason}, %{socket: socket} = state)
      when tag in [:tcp_error, :ssl_error] do
    {:noreply, handle_disconnect(state, reason)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, &Redaction.redact_state/1)
  end

  @impl true
  def terminate(_reason, state) do
    _ = disconnect_socket(state, :terminate)
    :ok
  end

  # --- Frame Processing ---

  defp process_frames([], state), do: {:ok, state}

  defp process_frames([frame | rest], state) do
    case handle_ws_frame(frame, state) do
      {:ok, next_state} -> process_frames(rest, next_state)
      {:disconnect, reason, next_state} -> {:disconnect, reason, next_state}
    end
  end

  defp handle_ws_frame({:ping, payload}, state) do
    case push_ws_frame(state, {:pong, payload}) do
      {:ok, state} -> {:ok, state}
      {:error, reason, state} -> {:disconnect, reason, state}
    end
  end

  defp handle_ws_frame({:pong, _payload}, state), do: {:ok, state}

  defp handle_ws_frame({:close, 4007, reason}, state) do
    # Explicitly replaced by a newer host registration: do not fight in a reconnect loop.
    {:disconnect, {:replaced, reason}, %{state | reconnect?: false}}
  end

  defp handle_ws_frame({:close, code, reason}, state) do
    {:disconnect, {:remote_close, code, reason}, state}
  end

  defp handle_ws_frame({:binary, data}, %{phase: :await_challenge} = state) do
    with {:ok, {:control, %{"t" => "auth_challenge", "nonce" => nonce} = msg}} <-
           Frame.decode_frame(data) do
      required? = msg["required"] == true

      if required? and (is_nil(state.secret) or state.secret == "") do
        {:disconnect, :secret_required, state}
      else
        mac = Auth.hmac_hex(state.secret, nonce)
        auth_bin = Frame.encode_control(%{"t" => "auth_response", "mac" => mac})
        hello_bin = Frame.encode_control(state.hello)

        with {:ok, state} <- push_ws_frame(state, {:binary, auth_bin}),
             {:ok, state} <- push_ws_frame(state, {:binary, hello_bin}) do
          if state.role == "host" do
            {:ok, %{state | phase: :await_host_ok}}
          else
            send(state.owner, {:relay_connected, self()})
            {:ok, %{state | phase: :ready}}
          end
        else
          {:error, reason, state} -> {:disconnect, reason, state}
        end
      end
    else
      _ -> {:disconnect, :invalid_auth_challenge, state}
    end
  end

  defp handle_ws_frame({:binary, data}, %{phase: :await_host_ok} = state) do
    case Frame.decode_envelope(data) do
      {:ok, 0, frame} ->
        case Frame.decode_frame(frame) do
          {:ok, {:control, %{"t" => "host_register_ok"}}} ->
            send(state.owner, {:relay_connected, self()})
            {:ok, %{state | phase: :ready}}

          {:ok, {:control, %{"t" => "error", "message" => msg}}} ->
            {:disconnect, {:relay_error, msg}, state}

          _ ->
            send(state.owner, {:relay_frame, self(), data})
            {:ok, state}
        end

      _ ->
        # A rejection error frame arrives bare (un-enveloped) before close
        case Frame.decode_frame(data) do
          {:ok, {:control, %{"t" => "error", "message" => msg}}} ->
            {:disconnect, {:relay_error, msg}, state}

          _ ->
            {:ok, state}
        end
    end
  end

  defp handle_ws_frame({:binary, data}, %{phase: :ready} = state) do
    send(state.owner, {:relay_frame, self(), data})
    {:ok, state}
  end

  defp handle_ws_frame(_other, state), do: {:ok, state}

  # --- Connection & TLS ---

  defp open_and_upgrade(state, target_url) do
    uri = URI.parse(target_url)
    scheme = String.downcase(uri.scheme || "ws")
    host = uri.host || "127.0.0.1"
    port = uri.port || if(scheme == "wss", do: 443, else: 80)
    path = build_request_path(uri)

    with {:ok, transport, socket} <- open_socket(scheme, host, port, state.tls_pin),
         :ok <- send_upgrade(transport, socket, host, port, path, state.secret),
         {:ok, status, trailing} <- read_upgrade_response(transport, socket) do
      if status == 101 do
        ws = %Mint.WebSocket{}

        {ws, frames} =
          if trailing == <<>> do
            {ws, []}
          else
            {:ok, ws, decoded} = Mint.WebSocket.decode(ws, trailing)
            {ws, decoded}
          end

        {:ok, transport, socket, ws, frames}
      else
        close_raw(transport, socket)
        {:error, {:http_upgrade_failed, status, trailing}}
      end
    end
  end

  defp open_socket("ws", host, port, _tls_pin) do
    {connect_addr, family_opts, _is_ip?} = resolve_connect_target(host)
    tcp_opts = [:binary | family_opts] ++ [active: false, nodelay: true]

    case :gen_tcp.connect(connect_addr, port, tcp_opts, @connect_timeout_ms) do
      {:ok, socket} -> {:ok, :gen_tcp, socket}
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_socket("wss", host, port, tls_pin) do
    {connect_addr, family_opts, is_ip?} = resolve_connect_target(host)
    host_charlist = String.to_charlist(unbracket_host(host))

    ssl_opts =
      if is_binary(tls_pin) and tls_pin != "" do
        [:binary | family_opts] ++
          [
            active: false,
            nodelay: true,
            verify: :verify_none,
            versions: [:"tlsv1.3", :"tlsv1.2"]
          ]
      else
        sni = if is_ip?, do: :disable, else: host_charlist

        [:binary | family_opts] ++
          [
            active: false,
            nodelay: true,
            verify: :verify_peer,
            cacerts: :public_key.cacerts_get(),
            server_name_indication: sni,
            customize_hostname_check: [
              match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
            ]
          ]
      end

    case :ssl.connect(connect_addr, port, ssl_opts, @connect_timeout_ms) do
      {:ok, socket} ->
        if is_binary(tls_pin) and tls_pin != "" do
          case verify_peer_pin(socket, tls_pin) do
            :ok ->
              {:ok, :ssl, socket}

            {:error, reason} ->
              :ssl.close(socket)
              {:error, reason}
          end
        else
          {:ok, :ssl, socket}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp open_socket(scheme, _host, _port, _pin), do: {:error, {:unsupported_scheme, scheme}}

  @doc false
  def resolve_connect_target(host) when is_binary(host) do
    clean = unbracket_host(host)
    charlist = String.to_charlist(clean)

    case :inet.parse_address(charlist) do
      {:ok, {_, _, _, _} = ip4} -> {ip4, [:inet], true}
      {:ok, {_, _, _, _, _, _, _, _} = ip6} -> {ip6, [:inet6], true}
      {:error, :einval} -> {charlist, [], false}
    end
  end

  @doc false
  def format_host_header(host, port) when is_binary(host) and is_integer(port) do
    clean = unbracket_host(host)

    if String.contains?(clean, ":") do
      "[#{clean}]:#{port}"
    else
      "#{clean}:#{port}"
    end
  end

  defp unbracket_host(host) do
    host |> String.trim() |> String.trim_leading("[") |> String.trim_trailing("]")
  end

  defp verify_peer_pin(ssl_socket, expected_pin) do
    case :ssl.peercert(ssl_socket) do
      {:ok, der_cert} ->
        actual =
          :crypto.hash(:sha256, der_cert)
          |> Base.encode16(case: :lower)

        if Plug.Crypto.secure_compare(actual, String.downcase(expected_pin)) do
          :ok
        else
          {:error, {:tls_pin_mismatch, expected: expected_pin, actual: actual}}
        end

      {:error, reason} ->
        {:error, {:peercert_failed, reason}}
    end
  end

  defp send_upgrade(transport, socket, host, port, path, secret) do
    key = :crypto.strong_rand_bytes(16) |> Base.encode64()

    headers =
      [
        {"Host", format_host_header(host, port)},
        {"Upgrade", "websocket"},
        {"Connection", "Upgrade"},
        {"Sec-WebSocket-Key", key},
        {"Sec-WebSocket-Version", "13"}
      ] ++
        if is_binary(secret) and secret != "" and Regex.match?(@room_path_regex, path) do
          [{"X-Termbridge-Room-Key", secret}]
        else
          []
        end

    raw_headers = Enum.map_join(headers, "\r\n", fn {k, v} -> "#{k}: #{v}" end)
    req = "GET #{path} HTTP/1.1\r\n#{raw_headers}\r\n\r\n"
    send_raw(transport, socket, req)
  end

  defp read_upgrade_response(transport, socket) do
    deadline = System.monotonic_time(:millisecond) + @connect_timeout_ms
    do_read_head(transport, socket, <<>>, deadline)
  end

  defp do_read_head(transport, socket, acc, deadline) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, trailing] ->
        [status_line | _] = String.split(head, "\r\n")

        case String.split(status_line, " ") do
          [_, code_str | _] ->
            {:ok, String.to_integer(code_str), trailing}

          _ ->
            {:error, {:invalid_http_status, status_line}}
        end

      [_incomplete] ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        if remaining == 0 do
          {:error, :upgrade_timeout}
        else
          case recv_raw(transport, socket, remaining) do
            {:ok, chunk} -> do_read_head(transport, socket, acc <> chunk, deadline)
            {:error, reason} -> {:error, reason}
          end
        end
    end
  end

  defp push_ws_frame(state, frame) do
    {:ok, ws, encoded} = Mint.WebSocket.encode(state.ws, frame)

    case send_raw(state.transport, state.socket, encoded) do
      :ok -> {:ok, %{state | ws: ws}}
      {:error, reason} -> {:error, reason, %{state | ws: ws}}
    end
  end

  defp handle_disconnect(state, reason, notify_on_initial_error? \\ false) do
    was_connected = state.phase == :ready or state.socket != nil
    state = disconnect_socket(state, reason)

    if was_connected or notify_on_initial_error? or not state.reconnect? do
      send(state.owner, {:relay_disconnected, self(), reason})
    end

    if state.reconnect? do
      ref = Process.send_after(self(), :connect, state.reconnect_ms)
      %{state | reconnect_timer: ref}
    else
      state
    end
  end

  defp disconnect_socket(state, _reason) do
    if state.reconnect_timer, do: Process.cancel_timer(state.reconnect_timer)
    if state.socket, do: close_raw(state.transport, state.socket)
    %{state | transport: nil, socket: nil, ws: nil, phase: :disconnected, reconnect_timer: nil}
  end

  defp build_request_path(%URI{path: nil, query: nil}), do: "/"
  defp build_request_path(%URI{path: "", query: nil}), do: "/"
  defp build_request_path(%URI{path: p, query: nil}), do: p
  defp build_request_path(%URI{path: nil, query: q}), do: "/?" <> q
  defp build_request_path(%URI{path: "", query: q}), do: "/?" <> q
  defp build_request_path(%URI{path: p, query: q}), do: p <> "?" <> q

  defp send_raw(:gen_tcp, sock, data), do: :gen_tcp.send(sock, data)
  defp send_raw(:ssl, sock, data), do: :ssl.send(sock, data)

  defp recv_raw(:gen_tcp, sock, timeout), do: :gen_tcp.recv(sock, 0, timeout)
  defp recv_raw(:ssl, sock, timeout), do: :ssl.recv(sock, 0, timeout)

  defp set_active_once(:gen_tcp, sock), do: :inet.setopts(sock, active: :once)
  defp set_active_once(:ssl, sock), do: :ssl.setopts(sock, active: :once)

  defp close_raw(:gen_tcp, sock), do: :gen_tcp.close(sock)
  defp close_raw(:ssl, sock), do: :ssl.close(sock)
end
