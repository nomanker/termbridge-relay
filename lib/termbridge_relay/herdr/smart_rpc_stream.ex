defmodule TermbridgeRelay.Herdr.SmartRpcStream do
  @moduledoc """
  Bandwidth-saving Herdr RPC stream (`stream_open("herdr-smart")`) that executes
  a single Herdr JSON-RPC locally against `herdr.sock`, hashes the deterministic
  response with SHA-256 (`etag`), and either:

    * Replies with a tiny ~48-byte `{"not_modified":true,"etag":"..."}` frame
      when `if_none_match` matches (0 bytes of terminal text sent over Relay!), or
    * Replies with a header line `{"not_modified":false,"etag":"...","gzip":true}\\n`
      followed by gzip-compressed response bytes (~4x-6x smaller than raw JSON).
  """

  use GenServer

  @max_req_bytes 64 * 1024
  @unix_timeout_ms 8_000
  @chunk_size 64 * 1024

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    owner = Keyword.fetch!(opts, :owner)
    stream_key = Keyword.fetch!(opts, :stream_key)
    herdr_socket = Keyword.fetch!(opts, :herdr_socket)

    {:ok,
     %{
       owner: owner,
       stream_key: stream_key,
       herdr_socket: herdr_socket,
       buf: <<>>,
       processed: false
     }}
  end

  @impl true
  def handle_cast({:write, data}, %{processed: true} = state) when is_binary(data) do
    {:noreply, state}
  end

  def handle_cast({:write, data}, state) when is_binary(data) do
    next = state.buf <> data

    cond do
      byte_size(next) > @max_req_bytes ->
        reply_error_and_stop(state, "smart rpc request too large")

      String.contains?(next, "\n") ->
        [line | _] = String.split(next, "\n", parts: 2)
        process_request(%{state | buf: <<>>, processed: true}, String.trim(line))

      true ->
        {:noreply, %{state | buf: next}}
    end
  end

  def handle_cast(:half_close, %{processed: true} = state) do
    {:noreply, state}
  end

  def handle_cast(:half_close, state) do
    trimmed = String.trim(state.buf)

    if trimmed == "" do
      reply_error_and_stop(state, "empty smart rpc request")
    else
      process_request(%{state | buf: <<>>, processed: true}, trimmed)
    end
  end

  def handle_cast(:close, state) do
    {:stop, :normal, state}
  end

  @impl true
  def handle_info(_other, state), do: {:noreply, state}

  defp process_request(state, raw_json) do
    with {:ok, envelope} when is_map(envelope) <- Jason.decode(raw_json),
         req when is_map(req) <- envelope["req"],
         {:ok, raw_resp} <- call_local_herdr(state.herdr_socket, req) do
      etag = compute_etag(raw_resp)
      if_none_match = envelope["if_none_match"]
      want_gzip? = envelope["gzip"] != false

      if is_binary(if_none_match) and if_none_match != "" and if_none_match == etag do
        header = Jason.encode!(%{"not_modified" => true, "etag" => etag}) <> "\n"
        send(state.owner, {:unix_data, state.stream_key, header})
      else
        {payload, gzipped?} =
          if want_gzip? do
            {:zlib.gzip(raw_resp), true}
          else
            {raw_resp, false}
          end

        header =
          Jason.encode!(%{
            "not_modified" => false,
            "etag" => etag,
            "gzip" => gzipped?,
            "size" => byte_size(payload)
          }) <> "\n"

        send(state.owner, {:unix_data, state.stream_key, header})
        send_chunks(state, payload)
      end

      send(state.owner, {:unix_eof, state.stream_key})
      send(state.owner, {:unix_closed, state.stream_key})
      {:stop, :normal, state}
    else
      {:error, reason} ->
        reply_error_and_stop(state, format_err(reason))

      _ ->
        reply_error_and_stop(state, "invalid smart rpc envelope")
    end
  end

  defp call_local_herdr(socket_path, req) do
    # Normalize request ID to a constant so unchanged Herdr responses produce
    # identical SHA-256 ETags across consecutive polls.
    normalized_req = Map.put(req, "id", "s")
    payload = Jason.encode!(normalized_req) <> "\n"

    case :gen_tcp.connect(
           {:local, String.to_charlist(socket_path)},
           0,
           [:binary, active: false, exit_on_close: false],
           @unix_timeout_ms
         ) do
      {:ok, sock} ->
        try do
          with :ok <- :gen_tcp.send(sock, payload),
               :ok <- :gen_tcp.shutdown(sock, :write),
               {:ok, raw} <- read_all(sock, <<>>, System.monotonic_time(:millisecond) + @unix_timeout_ms) do
            trimmed = String.trim(raw)

            if trimmed == "" do
              {:error, "empty response from local Herdr"}
            else
              first_line = trimmed |> String.split("\n", parts: 2) |> List.first()
              {:ok, first_line}
            end
          end
        after
          :gen_tcp.close(sock)
        end

      {:error, reason} ->
        {:error, "cannot connect to Herdr socket: #{inspect(reason)}"}
    end
  end

  defp read_all(sock, acc, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    if remaining == 0 do
      {:error, "local Herdr RPC timeout"}
    else
      case :gen_tcp.recv(sock, 0, remaining) do
        {:ok, chunk} ->
          next = acc <> chunk

          case :binary.split(next, "\n") do
            [line, _rest] when byte_size(line) > 0 -> {:ok, line}
            _ -> read_all(sock, next, deadline)
          end

        {:error, :closed} ->
          {:ok, acc}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp compute_etag(raw_resp) do
    :crypto.hash(:sha256, raw_resp)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp send_chunks(_state, <<>>), do: :ok

  defp send_chunks(state, data) when byte_size(data) <= @chunk_size do
    send(state.owner, {:unix_data, state.stream_key, data})
    :ok
  end

  defp send_chunks(state, <<chunk::binary-size(@chunk_size), rest::binary>>) do
    send(state.owner, {:unix_data, state.stream_key, chunk})
    send_chunks(state, rest)
  end

  defp reply_error_and_stop(state, message) do
    err = Jason.encode!(%{"error" => message}) <> "\n"
    send(state.owner, {:unix_data, state.stream_key, err})
    send(state.owner, {:unix_eof, state.stream_key})
    send(state.owner, {:unix_closed, state.stream_key})
    {:stop, :normal, state}
  end

  defp format_err(msg) when is_binary(msg), do: msg
  defp format_err(other), do: inspect(other)
end
