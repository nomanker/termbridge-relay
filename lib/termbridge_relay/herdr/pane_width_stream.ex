defmodule TermbridgeRelay.Herdr.PaneWidthStream do
  @moduledoc """
  Handles `"pane-width"` tunnel streams so mobile clients can optionally resize
  a Herdr pane's PTY column width (e.g. 46–56 cols) to make TUIs (`agy`, Claude,
  Codex, vim, shells) natively re-wrap and redraw for narrow phone screens, and
  cleanly restore the original desktop width afterward.

  Wire format over a single stream:
  1. Client sends one JSON line + `half_close`:
     - `{"action":"status","pane_id":"w9:p6"}\\n`
     - `{"action":"set","pane_id":"w9:p6","cols":50}\\n`
     - `{"action":"restore","pane_id":"w9:p6"}\\n`
  2. Host replies with one JSON line + `half_close` + `close`:
     - `{"ok":true,"pane_id":"w9:p6","cols":50,"desktop_cols":155,"mobile_active":true}\\n`
     - or `{"ok":false,"error":"..."}\\n`
  """

  use GenServer

  @max_req_bytes 8 * 1024
  @unix_timeout_ms 6_000
  @min_cols 36
  @max_cols 240
  @ets_table :termbridge_pane_width_orig
  @tty_regex ~r/\A(?:ttys?\d+|pts\/\d+)\z/

  @doc "Creates the shared ETS table storing original desktop widths. Call from a long-lived process."
  def ensure_table do
    ensure_ets_table()
  end

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    owner = Keyword.fetch!(opts, :owner)
    stream_key = Keyword.fetch!(opts, :stream_key)
    herdr_socket = Keyword.fetch!(opts, :herdr_socket)
    ensure_ets_table()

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
        reply_and_stop(state, %{"ok" => false, "error" => "request too large"})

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
      reply_and_stop(state, %{"ok" => false, "error" => "empty pane-width request"})
    else
      process(%{state | buf: <<>>, processed: true}, trimmed)
    end
  end

  def handle_cast(:close, state) do
    {:stop, :normal, state}
  end

  @impl true
  def handle_info(_other, state), do: {:noreply, state}

  # --- Core Logic ---

  defp process(state, raw_json) do
    case Jason.decode(raw_json) do
      {:ok, %{"action" => action, "pane_id" => pane_id} = req}
      when is_binary(action) and is_binary(pane_id) and pane_id != "" ->
        result = handle_action(state.herdr_socket, action, pane_id, req)
        reply_and_stop(state, result)

      _ ->
        reply_and_stop(state, %{
          "ok" => false,
          "error" => "invalid pane-width request (expected {\"action\", \"pane_id\"})"
        })
    end
  end

  defp handle_action(socket_path, action, pane_id, req) do
    with {:ok, tty_path, layout_cols} <- resolve_pane_tty(socket_path, pane_id),
         {:ok, {_cur_rows, cur_cols}} <- read_tty_size(tty_path) do
      saved_orig = lookup_orig_cols(pane_id)

      case action do
        "status" ->
          desktop_cols = saved_orig || max(layout_cols, cur_cols)
          mobile_active = mobile_active?(cur_cols, saved_orig, layout_cols)

          %{
            "ok" => true,
            "pane_id" => pane_id,
            "cols" => cur_cols,
            "desktop_cols" => desktop_cols,
            "mobile_active" => mobile_active
          }

        "set" ->
          target_cols = clamp_cols(req["cols"])
          # Save desktop width before shrinking; refresh saved width if desktop was widened manually.
          desktop_cols =
            cond do
              cur_cols >= 80 ->
                save_orig_cols(pane_id, cur_cols)
                cur_cols

              is_integer(saved_orig) and saved_orig > 0 ->
                saved_orig

              layout_cols > 0 ->
                save_orig_cols(pane_id, layout_cols)
                layout_cols

              true ->
                save_orig_cols(pane_id, cur_cols)
                cur_cols
            end

          case set_tty_cols(tty_path, target_cols) do
            :ok ->
              actual_cols =
                case read_tty_size(tty_path) do
                  {:ok, {_, c}} -> c
                  _ -> target_cols
                end

              %{
                "ok" => true,
                "pane_id" => pane_id,
                "cols" => actual_cols,
                "desktop_cols" => desktop_cols,
                "mobile_active" => actual_cols < desktop_cols - 8
              }

            {:error, reason} ->
              %{"ok" => false, "error" => reason}
          end

        "restore" ->
          target_cols =
            cond do
              is_integer(saved_orig) and saved_orig >= @min_cols -> saved_orig
              layout_cols >= @min_cols -> layout_cols
              true -> 120
            end

          case set_tty_cols(tty_path, target_cols) do
            :ok ->
              clear_orig_cols(pane_id)

              actual_cols =
                case read_tty_size(tty_path) do
                  {:ok, {_, c}} -> c
                  _ -> target_cols
                end

              %{
                "ok" => true,
                "pane_id" => pane_id,
                "cols" => actual_cols,
                "desktop_cols" => actual_cols,
                "mobile_active" => false
              }

            {:error, reason} ->
              %{"ok" => false, "error" => reason}
          end

        other ->
          %{"ok" => false, "error" => "unsupported action: #{other}"}
      end
    else
      {:error, reason} ->
        %{"ok" => false, "error" => reason}
    end
  end

  # --- Pure Helpers (tested directly) ---

  @doc false
  def clamp_cols(n) when is_integer(n), do: n |> max(@min_cols) |> min(@max_cols)
  def clamp_cols(n) when is_float(n), do: n |> trunc() |> clamp_cols()
  def clamp_cols(_), do: 50

  @doc false
  def parse_stty_size(output) when is_binary(output) do
    case String.split(String.trim(output), ~r/\s+/, trim: true) do
      [rows_s, cols_s] ->
        with {rows, ""} <- Integer.parse(rows_s),
             {cols, ""} <- Integer.parse(cols_s),
             true <- rows > 0 and cols > 0 do
          {:ok, {rows, cols}}
        else
          _ -> {:error, "unexpected stty size output: #{inspect(output)}"}
        end

      _ ->
        {:error, "unexpected stty size output: #{inspect(output)}"}
    end
  end

  @doc false
  def validate_tty_name(raw) when is_binary(raw) do
    cleaned = raw |> String.trim() |> String.trim_leading("/dev/")

    if Regex.match?(@tty_regex, cleaned) do
      {:ok, "/dev/" <> cleaned}
    else
      {:error, "pane has no valid tty (#{inspect(cleaned)})"}
    end
  end

  @doc false
  def mobile_active?(cur_cols, saved_orig, layout_cols) do
    cond do
      is_integer(saved_orig) and saved_orig > 0 and cur_cols < saved_orig - 8 -> true
      is_integer(layout_cols) and layout_cols > 0 and cur_cols <= 72 and cur_cols < layout_cols - 15 -> true
      true -> false
    end
  end

  # --- System / Herdr Interaction ---

  defp resolve_pane_tty(socket_path, pane_id) do
    with {:ok, pinfo_resp} <- call_herdr(socket_path, "pane.process_info", %{"pane_id" => pane_id}),
         shell_pid when is_integer(shell_pid) and shell_pid > 0 <-
           get_in(pinfo_resp, ["result", "process_info", "shell_pid"]),
         {:ok, tty_path} <- lookup_pid_tty(shell_pid) do
      layout_cols =
        case call_herdr(socket_path, "pane.layout", %{"pane_id" => pane_id}) do
          {:ok, layout_resp} ->
            panes = get_in(layout_resp, ["result", "layout", "panes"]) || []

            case Enum.find(panes, fn p -> p["pane_id"] == pane_id end) do
              %{"rect" => %{"width" => w}} when is_integer(w) and w > 0 -> w
              _ -> 0
            end

          _ ->
            0
        end

      {:ok, tty_path, layout_cols}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, "unable to resolve shell process for pane #{pane_id}"}
    end
  end

  defp lookup_pid_tty(pid) do
    case System.cmd("ps", ["-o", "tty=", "-p", Integer.to_string(pid)], stderr_to_stdout: true) do
      {out, 0} -> validate_tty_name(out)
      {out, _} -> {:error, "ps failed: #{String.trim(out)}"}
    end
  rescue
    e -> {:error, "ps error: #{Exception.message(e)}"}
  end

  defp read_tty_size(tty_path) do
    flag = stty_file_flag()

    case System.cmd(stty_bin(), [flag, tty_path, "size"], stderr_to_stdout: true) do
      {out, 0} -> parse_stty_size(out)
      {out, _} -> {:error, "stty size failed: #{String.trim(out)}"}
    end
  rescue
    e -> {:error, "stty size error: #{Exception.message(e)}"}
  end

  defp set_tty_cols(tty_path, cols) do
    flag = stty_file_flag()

    case System.cmd(stty_bin(), [flag, tty_path, "cols", Integer.to_string(cols)],
           stderr_to_stdout: true
         ) do
      {_out, 0} -> :ok
      {out, _} -> {:error, "stty cols failed: #{String.trim(out)}"}
    end
  rescue
    e -> {:error, "stty cols error: #{Exception.message(e)}"}
  end

  defp stty_bin do
    cond do
      File.exists?("/bin/stty") -> "/bin/stty"
      File.exists?("/usr/bin/stty") -> "/usr/bin/stty"
      true -> "stty"
    end
  end

  defp stty_file_flag do
    case :os.type() do
      {:unix, :darwin} -> "-f"
      {:unix, :freebsd} -> "-f"
      _ -> "-F"
    end
  end

  defp call_herdr(socket_path, method, params) do
    payload = Jason.encode!(%{"id" => "pw", "method" => method, "params" => params}) <> "\n"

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
        {:error, "cannot connect to Herdr socket: #{inspect(reason)}"}
    end
  end

  defp read_line(sock, acc, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    if remaining == 0 do
      {:error, "local Herdr RPC timeout"}
    else
      case :gen_tcp.recv(sock, 0, remaining) do
        {:ok, chunk} ->
          next = acc <> chunk

          case :binary.split(next, "\n") do
            [line, _] when byte_size(line) > 0 -> {:ok, line}
            _ -> read_line(sock, next, deadline)
          end

        {:error, :closed} ->
          if String.trim(acc) == "", do: {:error, "empty Herdr response"}, else: {:ok, String.trim(acc)}

        {:error, reason} ->
          {:error, inspect(reason)}
      end
    end
  end

  # --- ETS Tracking of Original Desktop Widths ---

  defp ensure_ets_table do
    if :ets.whereis(@ets_table) == :undefined do
      try do
        :ets.new(@ets_table, [:named_table, :public, :set])
      rescue
        ArgumentError -> :ok
      end
    end
  end

  defp lookup_orig_cols(pane_id) do
    ensure_ets_table()

    case :ets.lookup(@ets_table, pane_id) do
      [{^pane_id, cols}] when is_integer(cols) -> cols
      _ -> nil
    end
  end

  defp save_orig_cols(pane_id, cols) do
    ensure_ets_table()
    :ets.insert(@ets_table, {pane_id, cols})
    :ok
  end

  defp clear_orig_cols(pane_id) do
    ensure_ets_table()
    :ets.delete(@ets_table, pane_id)
    :ok
  end

  defp reply_and_stop(state, map) do
    json = Jason.encode!(map) <> "\n"
    send(state.owner, {:unix_data, state.stream_key, json})
    send(state.owner, {:unix_eof, state.stream_key})
    send(state.owner, {:unix_closed, state.stream_key})
    {:stop, :normal, state}
  end
end
