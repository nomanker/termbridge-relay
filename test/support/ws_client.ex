defmodule TermbridgeRelay.Test.WSClient do
  @moduledoc """
  Deterministic RFC 6455 WebSocket test client using passive `:gen_tcp` +
  `Mint.WebSocket` frame codec. Handles HTTP 101 responses that coalesce with
  the server's immediate `auth_challenge` frame cleanly in a single TCP read.
  """

  alias TermbridgeRelay.Protocol.{Auth, Frame}

  defstruct [:socket, :ws, frames: []]

  @spec http_request(pos_integer(), String.t(), String.t(), list(), binary()) ::
          {:ok, integer(), list(), binary()}
  def http_request(port, method, path, headers \\ [], body \\ "") do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, protocols: [:http1], mode: :passive)
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
    result = collect_http_response(conn, ref, nil, [], [], deadline(3_000))
    Mint.HTTP.close(conn)
    result
  end

  @spec connect(pos_integer(), String.t(), list()) ::
          {:ok, %__MODULE__{}} | {:http_error, integer(), binary()} | {:error, term()}
  def connect(port, path, headers \\ []) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, nodelay: true])
    key = :crypto.strong_rand_bytes(16) |> Base.encode64()

    req_headers =
      [
        {"Host", "127.0.0.1:#{port}"},
        {"Upgrade", "websocket"},
        {"Connection", "Upgrade"},
        {"Sec-WebSocket-Key", key},
        {"Sec-WebSocket-Version", "13"}
      ] ++ headers

    header_lines = Enum.map_join(req_headers, "\r\n", fn {k, v} -> "#{k}: #{v}" end)
    request = "GET #{path} HTTP/1.1\r\n#{header_lines}\r\n\r\n"
    :ok = :gen_tcp.send(socket, request)

    case read_http_head(socket, <<>>, deadline(3_000)) do
      {:ok, head, trailing} ->
        [status_line | _raw_headers] = String.split(head, "\r\n")
        [_, status_str | _] = String.split(status_line, " ")
        status = String.to_integer(status_str)

        if status == 101 do
          ws = %Mint.WebSocket{}

          {ws, frames} =
            if trailing == <<>> do
              {ws, []}
            else
              {:ok, ws, decoded} = Mint.WebSocket.decode(ws, trailing)
              {ws, decoded}
            end

          {:ok, %__MODULE__{socket: socket, ws: ws, frames: frames}}
        else
          :gen_tcp.close(socket)
          {:http_error, status, trailing}
        end

      {:error, reason} ->
        :gen_tcp.close(socket)
        {:error, reason}
    end
  end

  @spec connect_room(pos_integer(), String.t()) :: {:ok, %__MODULE__{}}
  def connect_room(port, secret) do
    room_id = Auth.room_id_for_secret(secret)

    {:ok, client} = connect(port, "/r/#{room_id}", [{"X-Termbridge-Room-Key", secret}])
    {:ok, {:binary, challenge_bin}, client} = recv_frame(client)

    {:ok, {:control, %{"t" => "auth_challenge", "nonce" => nonce, "required" => true}}} =
      Frame.decode_frame(challenge_bin)

    mac = Auth.hmac_hex(secret, nonce)
    {:ok, client} = send_binary(client, Frame.encode_control(%{"t" => "auth_response", "mac" => mac}))
    {:ok, client}
  end

  @spec send_binary(%__MODULE__{}, binary()) :: {:ok, %__MODULE__{}}
  def send_binary(%__MODULE__{} = client, data) when is_binary(data) do
    {:ok, ws, encoded} = Mint.WebSocket.encode(client.ws, {:binary, data})
    :ok = :gen_tcp.send(client.socket, encoded)
    {:ok, %{client | ws: ws}}
  end

  @spec recv_frame(%__MODULE__{}, timeout()) :: {:ok, term(), %__MODULE__{}} | {:error, term()}
  def recv_frame(client, timeout \\ 3_000)

  def recv_frame(%__MODULE__{frames: [first | rest]} = client, _timeout) do
    {:ok, first, %{client | frames: rest}}
  end

  def recv_frame(%__MODULE__{} = client, timeout) do
    do_recv(client, deadline(timeout))
  end

  @spec close(%__MODULE__{}, integer(), String.t()) :: :ok
  def close(%__MODULE__{} = client, code \\ 1000, reason \\ "done") do
    with {:ok, _ws, encoded} <- Mint.WebSocket.encode(client.ws, {:close, code, reason}) do
      _ = :gen_tcp.send(client.socket, encoded)
    end

    :gen_tcp.close(client.socket)
    :ok
  end

  # --- Internals ---

  defp do_recv(client, dl) do
    case remaining_ms(dl) do
      0 ->
        {:error, :timeout}

      remaining ->
        case :gen_tcp.recv(client.socket, 0, remaining) do
          {:ok, chunk} ->
            {:ok, ws, decoded} = Mint.WebSocket.decode(client.ws, chunk)
            client = %{client | ws: ws}

            case decoded do
              [first | rest] -> {:ok, first, %{client | frames: client.frames ++ rest}}
              [] -> do_recv(client, dl)
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp read_http_head(socket, acc, dl) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, trailing] ->
        {:ok, head, trailing}

      [_incomplete] ->
        case remaining_ms(dl) do
          0 ->
            {:error, :timeout}

          remaining ->
            case :gen_tcp.recv(socket, 0, remaining) do
              {:ok, chunk} -> read_http_head(socket, acc <> chunk, dl)
              {:error, reason} -> {:error, reason}
            end
        end
    end
  end

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout
  defp remaining_ms(dl), do: max(dl - System.monotonic_time(:millisecond), 0)

  defp collect_http_response(conn, ref, status, headers, chunks, dl) do
    case remaining_ms(dl) do
      0 ->
        {:error, :timeout}

      remaining ->
        case Mint.HTTP.recv(conn, 0, remaining) do
          {:ok, conn, responses} ->
            {status, headers, chunks, done?} =
              Enum.reduce(responses, {status, headers, chunks, false}, fn
                {:status, ^ref, s}, {_, h, c, d} -> {s, h, c, d}
                {:headers, ^ref, h}, {s, prev, c, d} -> {s, prev ++ h, c, d}
                {:data, ^ref, data}, {s, h, c, d} -> {s, h, [data | c], d}
                {:done, ^ref}, {s, h, c, _} -> {s, h, c, true}
                _, acc -> acc
              end)

            if done? do
              {:ok, status, headers, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
            else
              collect_http_response(conn, ref, status, headers, chunks, dl)
            end

          {:error, _conn, reason, _} ->
            {:error, reason}
        end
    end
  end
end
