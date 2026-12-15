defmodule TermbridgeRelay.AgentChat.Stream do
  @moduledoc """
  Handles `"agent-chat"` tunnel streams for native mobile Chat Mode.

  Uses the same bandwidth-saving ETag + Gzip wire format as `"herdr-smart"`:
  1. Client sends one JSON line + `half_close`:
     `{"pane_id":"w9:p6","limit":60,"if_none_match":"<etag>","gzip":true}\\n`
  2. Host queries Herdr for pane agent metadata, dispatches to the matching
     `AgentChat.Adapter` (`Agy` / `Codex`), decodes bounded recent messages,
     computes a SHA-256 ETag, and replies:
     - Unchanged: `{"not_modified":true,"etag":"..."}\\n` (~50 bytes)
     - Changed:   `{"not_modified":false,"etag":"...","gzip":true,"size":...}\\n` + gzipped JSON
  """

  use GenServer

  alias TermbridgeRelay.AgentChat.Adapter

  @max_req_bytes 16 * 1024
  @unix_timeout_ms 6_000
  @chunk_size 64 * 1024
  @default_limit 24
  @max_limit 200
  # Read at most the tail 2 MiB of huge multi-hour transcripts to keep poll latency < 10ms.
  @max_tail_bytes 2 * 1024 * 1024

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
  def handle_cast({:write, _data}, %{processed: true} = state), do: {:noreply, state}

  def handle_cast({:write, data}, state) when is_binary(data) do
    next = state.buf <> data

    cond do
      byte_size(next) > @max_req_bytes ->
        reply_error_and_stop(state, "agent-chat request too large")

      String.contains?(next, "\n") ->
        [line | _] = String.split(next, "\n", parts: 2)
        process(%{state | buf: <<>>, processed: true}, String.trim(line))

      true ->
        {:noreply, %{state | buf: next}}
    end
  end

  def handle_cast(:half_close, %{processed: true} = state), do: {:noreply, state}

  def handle_cast(:half_close, state) do
    trimmed = String.trim(state.buf)

    if trimmed == "" do
      reply_error_and_stop(state, "empty agent-chat request")
    else
      process(%{state | buf: <<>>, processed: true}, trimmed)
    end
  end

  def handle_cast(:close, state) do
    {:stop, :normal, state}
  end

  @impl true
  def handle_info(_other, state), do: {:noreply, state}

  # --- Request Handling ---

  defp process(state, raw_json) do
    case Jason.decode(raw_json) do
      {:ok, %{"pane_id" => pane_id} = req} when is_binary(pane_id) and pane_id != "" ->
        limit = clamp_limit(req["limit"])
        include_tool_details? = req["include_tool_details"] == true
        if_none_match = req["if_none_match"]
        want_gzip? = req["gzip"] != false

        payload_map = build_chat_payload(state.herdr_socket, pane_id, limit, include_tool_details?)
        encoded = Jason.encode!(payload_map)
        etag = compute_etag(encoded)

        if is_binary(if_none_match) and if_none_match != "" and if_none_match == etag do
          header = Jason.encode!(%{"not_modified" => true, "etag" => etag}) <> "\n"
          send(state.owner, {:unix_data, state.stream_key, header})
        else
          {wire_body, gzipped?} =
            if want_gzip? do
              {:zlib.gzip(encoded), true}
            else
              {encoded, false}
            end

          header =
            Jason.encode!(%{
              "not_modified" => false,
              "etag" => etag,
              "gzip" => gzipped?,
              "size" => byte_size(wire_body)
            }) <> "\n"

          send(state.owner, {:unix_data, state.stream_key, header})
          send_chunks(state, wire_body)
        end

        send(state.owner, {:unix_eof, state.stream_key})
        send(state.owner, {:unix_closed, state.stream_key})
        {:stop, :normal, state}

      _ ->
        reply_error_and_stop(state, "invalid agent-chat request (expected {\"pane_id\": \"...\"})")
    end
  end

  @doc false
  def build_chat_payload(herdr_socket, pane_id, limit, include_tool_details? \\ false) do
    pane_ctx = fetch_pane_context(herdr_socket, pane_id)
    agent_name = pane_ctx[:agent]
    agent_status = pane_ctx[:agent_status] || "unknown"

    case Adapter.for_agent(agent_name) do
      nil ->
        %{
          "ok" => true,
          "supported" => false,
          "provider" => agent_name || "",
          "state" => "unsupported",
          "agent_status" => agent_status,
          "reason" => unsupported_reason(agent_name),
          "messages" => [],
          "has_more" => false,
          "total" => 0
        }

      adapter when is_atom(adapter) and not is_nil(adapter) ->
        provider = apply(adapter, :provider, [])

        case apply(adapter, :locate, [pane_ctx, herdr_socket]) do
          :pending ->
            %{
              "ok" => true,
              "supported" => true,
              "provider" => provider,
              "state" => "pending",
              "agent_status" => agent_status,
              "reason" => nil,
              "messages" => [],
              "has_more" => false,
              "total" => 0
            }

          {:error, reason} ->
            %{
              "ok" => true,
              "supported" => true,
              "provider" => provider,
              "state" => "unavailable",
              "agent_status" => agent_status,
              "reason" => reason,
              "messages" => [],
              "has_more" => false,
              "total" => 0
            }

          {:ok, %{session_id: session_id, path: path}} ->
            case read_tail_lines(path) do
              {:ok, lines} ->
                case apply(adapter, :decode, [lines, session_id]) do
                  {:ok, all_msgs} ->
                    total = length(all_msgs)

                    trimmed =
                      all_msgs
                      |> Enum.take(-limit)
                      |> maybe_strip_tool_details(include_tool_details?)

                    %{
                      "ok" => true,
                      "supported" => true,
                      "provider" => provider,
                      "state" => "ready",
                      "agent_status" => agent_status,
                      "reason" => nil,
                      "messages" => trimmed,
                      "has_more" => total > length(trimmed),
                      "total" => total
                    }

                  {:error, reason} ->
                    %{
                      "ok" => true,
                      "supported" => true,
                      "provider" => provider,
                      "state" => "unavailable",
                      "agent_status" => agent_status,
                      "reason" => reason,
                      "messages" => [],
                      "has_more" => false,
                      "total" => 0
                    }
                end

              {:error, reason} ->
                %{
                  "ok" => true,
                  "supported" => true,
                  "provider" => provider,
                  "state" => "unavailable",
                  "agent_status" => agent_status,
                  "reason" => reason,
                  "messages" => [],
                  "has_more" => false,
                  "total" => 0
                }
            end
        end
    end
  end

  defp unsupported_reason(nil), do: "当前终端未检测到 AGY 或 Codex，请切回终端视图"
  defp unsupported_reason(""), do: "当前终端未检测到 AGY 或 Codex，请切回终端视图"
  defp unsupported_reason(name), do: "对话视图暂未接入 #{name}（当前支持 AGY / Codex），请切回终端视图"

  # --- Herdr Context Lookup ---

  defp fetch_pane_context(herdr_socket, pane_id) do
    pane_info =
      case call_herdr(herdr_socket, "pane.get", %{"pane_id" => pane_id}) do
        {:ok, resp} -> get_in(resp, ["result", "pane"]) || %{}
        _ -> %{}
      end

    agent_info =
      case call_herdr(herdr_socket, "agent.get", %{"pane_id" => pane_id}) do
        {:ok, resp} -> get_in(resp, ["result", "agent"]) || %{}
        _ -> %{}
      end

    process_info =
      case call_herdr(herdr_socket, "pane.process_info", %{"pane_id" => pane_id}) do
        {:ok, resp} -> get_in(resp, ["result", "process_info"]) || %{}
        _ -> %{}
      end

    agent_from_proc = infer_agent_from_process(process_info)

    %{
      pane_id: pane_id,
      agent: pane_info["agent"] || agent_info["agent"] || agent_from_proc,
      agent_status: pane_info["agent_status"] || agent_info["agent_status"] || "unknown",
      agent_session: pane_info["agent_session"] || agent_info["agent_session"],
      process_info: process_info
    }
  end

  defp infer_agent_from_process(%{"foreground_processes" => procs}) when is_list(procs) do
    Enum.find_value(procs, fn p ->
      name = String.downcase(to_string(p["name"] || p["argv0"] || ""))

      cond do
        name in ["agy", "antigravity", "antigravity-cli"] -> "agy"
        name == "codex" -> "codex"
        true -> nil
      end
    end)
  end

  defp infer_agent_from_process(_), do: nil

  defp read_tail_lines(path) do
    case File.stat(path) do
      {:ok, %{size: size}} ->
        if size <= @max_tail_bytes do
          case File.read(path) do
            {:ok, bin} -> {:ok, String.split(bin, "\n", trim: true)}
            {:error, reason} -> {:error, "读取对话记录失败: #{inspect(reason)}"}
          end
        else
          # For very large files, keep the first line (for session_meta verification)
          # plus the tail @max_tail_bytes starting at the next clean newline boundary.
          case File.open(path, [:read, :binary]) do
            {:ok, io} ->
              try do
                first_line =
                  case IO.binread(io, :line) do
                    bin when is_binary(bin) -> String.trim_trailing(bin, "\n")
                    _ -> nil
                  end

                offset = max(0, size - @max_tail_bytes)
                {:ok, _} = :file.position(io, offset)

                tail_bin =
                  case IO.binread(io, :eof) do
                    bin when is_binary(bin) -> bin
                    _ -> <<>>
                  end

                # Drop the first partial line when seeking mid-file.
                tail_lines =
                  case :binary.split(tail_bin, "\n") do
                    [_partial, rest] -> String.split(rest, "\n", trim: true)
                    _ -> []
                  end

                all = if is_binary(first_line) and first_line != "", do: [first_line | tail_lines], else: tail_lines
                {:ok, all}
              after
                File.close(io)
              end

            {:error, reason} ->
              {:error, "打开对话记录失败: #{inspect(reason)}"}
          end
        end

      {:error, reason} ->
        {:error, "读取对话记录状态失败: #{inspect(reason)}"}
    end
  end

  defp call_herdr(socket_path, method, params) do
    payload = Jason.encode!(%{"id" => "ac", "method" => method, "params" => params}) <> "\n"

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
               {:ok, raw} <- read_line(sock, <<>>, System.monotonic_time(:millisecond) + @unix_timeout_ms),
               {:ok, decoded} when is_map(decoded) <- Jason.decode(raw) do
            if is_map(decoded["error"]) do
              {:error, decoded["error"]["message"] || "Herdr RPC error"}
            else
              {:ok, decoded}
            end
          end
        after
          :gen_tcp.close(sock)
        end

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp read_line(sock, acc, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    if remaining == 0 do
      {:error, "timeout"}
    else
      case :gen_tcp.recv(sock, 0, remaining) do
        {:ok, chunk} ->
          next = acc <> chunk

          case :binary.split(next, "\n") do
            [line, _] when byte_size(line) > 0 -> {:ok, line}
            _ -> read_line(sock, next, deadline)
          end

        {:error, :closed} ->
          if String.trim(acc) == "", do: {:error, "empty"}, else: {:ok, String.trim(acc)}

        {:error, reason} ->
          {:error, inspect(reason)}
      end
    end
  end

  defp clamp_limit(n) when is_integer(n), do: n |> max(10) |> min(@max_limit)
  defp clamp_limit(_), do: @default_limit

  defp maybe_strip_tool_details(msgs, true), do: msgs

  defp maybe_strip_tool_details(msgs, false) do
    Enum.map(msgs, fn msg ->
      blocks =
        Enum.map(msg.blocks, fn
          %{type: "tool_call"} = b ->
            b |> Map.delete(:args) |> Map.delete(:output)

          other ->
            other
        end)

      %{msg | blocks: blocks}
    end)
  end

  defp compute_etag(raw) do
    :crypto.hash(:sha256, raw)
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
end
