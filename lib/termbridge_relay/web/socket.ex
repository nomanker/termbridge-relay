defmodule TermbridgeRelay.Web.Socket do
  @moduledoc """
  `WebSock` connection process for both Hosts and Clients.

  Lifecycle:
    1. `:auth`     — sends `auth_challenge`, expects `auth_response`
    2. `:hello`    — expects `hello`, registers into the room's `Room.Server`
    3. Established — `:host`, `:client`, or `:observer`
       Hot-path binary frames are forwarded directly between socket processes
       using the room's read-concurrent `:ets` table (no GenServer hop).
  """

  @behaviour WebSock

  alias TermbridgeRelay.Config
  alias TermbridgeRelay.Protocol.{Auth, CloseCode, Frame}
  alias TermbridgeRelay.Room.{Manager, Server}
  alias TermbridgeRelay.Tenants.Policy

  @impl true
  def init(opts) do
    room_id = Map.fetch!(opts, :room_id)
    secret = Map.get(opts, :secret)
    quotas = Map.get(opts, :quotas, Config.default_quotas())
    heartbeat_ms = Map.get(opts, :heartbeat_ms, Config.heartbeat_ms())
    handshake_timeout_ms = Map.get(opts, :handshake_timeout_ms, Config.handshake_timeout_ms())

    nonce = Auth.generate_nonce()
    handshake_ref = Process.send_after(self(), :handshake_timeout, handshake_timeout_ms)
    heartbeat_ref = Process.send_after(self(), :heartbeat_tick, heartbeat_ms)

    state = %{
      room_id: room_id,
      secret: secret,
      quotas: quotas,
      nonce: nonce,
      phase: :auth,
      host_id: nil,
      host_pid: nil,
      client_id: nil,
      routes_ets: nil,
      atomics: nil,
      alive: true,
      heartbeat_ms: heartbeat_ms,
      heartbeat_ref: heartbeat_ref,
      handshake_ref: handshake_ref,
      rate_sec: System.monotonic_time(:second),
      rate_count: 0
    }

    send(self(), :send_challenge)
    {:ok, state}
  end

  @impl true
  def handle_in({data, opcode: :binary}, state) when is_binary(data) do
    with :ok <- check_frame_size(data, state.quotas),
         {:ok, state} <- check_rate_limit(state) do
      handle_binary(data, state)
    else
      {:error, code, message} ->
        reject(code, message, state)
    end
  end

  def handle_in({_data, opcode: :text}, state) do
    reject(CloseCode.bad_handshake(), "binary WebSocket frame required", state)
  end

  @impl true
  def handle_control({_payload, opcode: :pong}, state) do
    {:ok, %{state | alive: true}}
  end

  def handle_control({_payload, opcode: :ping}, state) do
    {:ok, %{state | alive: true}}
  end

  @impl true
  def handle_info(:send_challenge, %{phase: :auth} = state) do
    challenge =
      Frame.encode_control(%{
        "t" => "auth_challenge",
        "nonce" => state.nonce,
        "required" => is_binary(state.secret) and byte_size(state.secret) > 0
      })

    {:push, {:binary, challenge}, state}
  end

  def handle_info({:relay_send, frame}, state) when is_binary(frame) do
    {:push, {:binary, frame}, state}
  end

  def handle_info({:relay_close, code, reason}, state) do
    {:stop, :normal, {code, CloseCode.truncate_reason(reason)}, state}
  end

  def handle_info({:relay_error_close, code, reason}, state) do
    reject(code, reason, state)
  end

  def handle_info(:handshake_timeout, %{phase: phase} = state) when phase in [:auth, :hello] do
    reject(CloseCode.bad_handshake(), "handshake timeout", state)
  end

  def handle_info(:handshake_timeout, state) do
    {:ok, state}
  end

  def handle_info(:heartbeat_tick, %{alive: false} = state) do
    # If outbound frames are still draining (e.g. large file download over slow link),
    # the server's ping is queued behind them in TCP; keep alive until drained.
    case Process.info(self(), :message_queue_len) do
      {:message_queue_len, len} when len > 0 ->
        ref = Process.send_after(self(), :heartbeat_tick, state.heartbeat_ms)
        {:ok, %{state | heartbeat_ref: ref}}

      _ ->
        {:stop, :normal, {1001, "heartbeat timeout"}, state}
    end
  end

  def handle_info(:heartbeat_tick, state) do
    ref = Process.send_after(self(), :heartbeat_tick, state.heartbeat_ms)
    {:push, {:ping, <<>>}, %{state | alive: false, heartbeat_ref: ref}}
  end

  def handle_info(_other, state) do
    {:ok, state}
  end

  @impl true
  def terminate(_reason, _state) do
    :ok
  end

  # --- Phase Handlers ---

  defp handle_binary(data, %{phase: :auth} = state) do
    with {:ok, {:control, %{"t" => "auth_response"} = msg}} <- Frame.decode_frame(data),
         :ok <- verify_auth(state.secret, state.nonce, msg["mac"]) do
      {:ok, %{state | phase: :hello}}
    else
      {:ok, _other} ->
        reject(
          CloseCode.auth_failed(),
          "authentication failed: expected auth_response — set the matching password with `tb secret set`",
          state
        )

      {:error, reason} ->
        reject(
          CloseCode.auth_failed(),
          "authentication failed: #{reason} — set the matching password with `tb secret set`",
          state
        )
    end
  end

  defp handle_binary(data, %{phase: :hello} = state) do
    with {:ok, {:control, msg}} <- Frame.decode_frame(data),
         {:ok, hello} <- Frame.validate_hello(msg),
         {:ok, room_pid} <- Manager.get_or_start(state.room_id) do
      state = cancel_handshake_timer(state)

      result =
        case hello.role do
          :host -> Server.register_host(room_pid, self(), hello, state.quotas)
          :client -> Server.register_client(room_pid, self(), hello, state.quotas)
        end

      case result do
        {:ok, %{mode: :host} = reg} ->
          next_state = %{
            state
            | phase: :host,
              host_id: reg.host_id,
              routes_ets: reg.routes_ets,
              atomics: reg.atomics
          }

          push_initial(reg.initial_frames, next_state)

        {:ok, %{mode: :client} = reg} ->
          next_state = %{
            state
            | phase: :client,
              host_id: reg.host_id,
              host_pid: reg.host_pid,
              client_id: reg.client_id,
              routes_ets: reg.routes_ets,
              atomics: reg.atomics
          }

          push_initial(reg.initial_frames, next_state)

        {:ok, %{mode: :observer} = reg} ->
          next_state = %{
            state
            | phase: :observer,
              host_id: "",
              client_id: 0,
              routes_ets: reg.routes_ets,
              atomics: reg.atomics
          }

          push_initial(reg.initial_frames, next_state)

        {:error, code, message} ->
          reject(code, message, state)
      end
    else
      {:ok, _non_control} ->
        reject(CloseCode.bad_handshake(), "handshake failed: first frame must be hello", state)

      {:error, reason} when is_binary(reason) ->
        reject(CloseCode.bad_handshake(), "handshake failed: #{reason}", state)

      {:error, reason} ->
        reject(CloseCode.bad_handshake(), "handshake failed: #{inspect(reason)}", state)
    end
  end

  defp handle_binary(data, %{phase: :host} = state) do
    case Frame.decode_envelope(data) do
      {:ok, cid, frame} ->
        case Server.lookup_client(state.routes_ets, state.host_id, cid) do
          {:ok, client_pid} ->
            Server.record_bytes(state.atomics, 1, byte_size(frame))
            send(client_pid, {:relay_send, frame})
            {:ok, state}

          :error ->
            # Unknown or closed clientId is silently ignored (matches Node & CF relay).
            {:ok, state}
        end

      {:error, reason} ->
        reject(CloseCode.bad_handshake(), "forwarding failed: #{reason}", state)
    end
  end

  defp handle_binary(data, %{phase: :client} = state) do
    if Process.alive?(state.host_pid) do
      Server.record_bytes(state.atomics, 2, byte_size(data))
      send(state.host_pid, {:relay_send, Frame.encode_envelope(state.client_id, data)})
      {:ok, state}
    else
      reject(CloseCode.host_gone(), "host disconnected", state)
    end
  end

  defp handle_binary(_data, %{phase: :observer} = state) do
    reject(CloseCode.host_not_found(), "host not found: ", state)
  end

  # --- Helpers ---

  defp verify_auth(nil, _nonce, _mac), do: :ok
  defp verify_auth("", _nonce, _mac), do: :ok

  defp verify_auth(secret, nonce, mac) do
    if Auth.verify_mac?(secret, nonce, mac), do: :ok, else: {:error, "wrong password"}
  end

  defp check_frame_size(data, %Policy{max_frame_bytes: max}) do
    if byte_size(data) <= max do
      :ok
    else
      {:error, CloseCode.quota_exceeded(), "frame exceeds max size (#{max} bytes)"}
    end
  end

  defp check_rate_limit(%{quotas: %Policy{max_msgs_per_sec: limit}} = state) do
    now_sec = System.monotonic_time(:second)

    {sec, count} =
      if now_sec == state.rate_sec do
        {now_sec, state.rate_count + 1}
      else
        {now_sec, 1}
      end

    if count <= limit do
      {:ok, %{state | rate_sec: sec, rate_count: count}}
    else
      {:error, CloseCode.quota_exceeded(), "rate limit exceeded"}
    end
  end

  defp push_initial([], state), do: {:ok, state}
  defp push_initial(frames, state), do: {:push, frames, state}

  defp reject(code, message, state) do
    error_frame = Frame.encode_control(%{"t" => "error", "message" => message})
    {:stop, :normal, {code, CloseCode.truncate_reason(message)}, [{:binary, error_frame}], state}
  end

  defp cancel_handshake_timer(%{handshake_ref: nil} = state), do: state

  defp cancel_handshake_timer(%{handshake_ref: ref} = state) do
    Process.cancel_timer(ref)
    %{state | handshake_ref: nil}
  end
end
