defmodule TermbridgeRelay.AgentChat.Adapters.Agy do
  @moduledoc """
  Antigravity CLI (`agy`) transcript adapter.

  Deterministic session locator priority (zero guesswork):
    1. Herdr `agent_session` (`kind == "path"` directly, or `kind == "id"`).
    2. Live process file descriptors via `lsof -Fn -p <agy_pid>`:
       - `~/.gemini/antigravity-cli/presence/<uuid>.lock` (authoritative live lock;
         automatically tracks `/new` and `/resume` inside the same tab)
       - `~/.gemini/antigravity-cli/conversations/<uuid>.db*`
    3. `pane.process_info` argv (`--conversation=<uuid>` / `-r <uuid>`).
    4. If `agy` is running without an active conversation yet -> `:pending`.
  """

  @behaviour TermbridgeRelay.AgentChat.Adapter

  alias TermbridgeRelay.AgentChat.Adapter

  @uuid_re ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  @presence_re ~r/\.gemini\/antigravity-cli\/presence\/([0-9a-f-]{36})\.lock$/i
  @conv_db_re ~r/\.gemini\/antigravity-cli\/conversations\/([0-9a-f-]{36})\.db/i
  @user_req_re ~r/<USER_REQUEST>\s*(.*?)\s*<\/USER_REQUEST>/s

  @impl true
  def provider, do: "agy"

  @impl true
  def locate(pane_ctx, _herdr_socket) do
    case locate_from_herdr_session(pane_ctx[:agent_session]) do
      {:ok, loc} ->
        {:ok, loc}

      :pending ->
        :pending

      :none ->
        locate_from_process_info(pane_ctx[:process_info])
    end
  end

  @impl true
  def decode(lines, _session_id) when is_list(lines) do
    # Parse lines into raw events, pairing each GENERIC tool output onto the
    # earliest pending tool_call from the preceding PLANNER_RESPONSE.
    {messages_rev, _pending} =
      Enum.reduce(lines, {[], :queue.new()}, fn line, {acc, pending_q} ->
        case decode_json_line(line) do
          nil ->
            {acc, pending_q}

          %{"type" => "USER_INPUT"} = rec ->
            text = extract_user_text(rec["content"])

            if text == "" do
              {acc, pending_q}
            else
              msg = %{
                id: "agy-u-#{rec["step_index"] || length(acc)}",
                role: "user",
                ts: rec["created_at"],
                blocks: [%{type: "text", text: Adapter.truncate(text, Adapter.max_text_chars())}]
              }

              {[msg | acc], :queue.new()}
            end

          %{"type" => "PLANNER_RESPONSE"} = rec ->
            step = rec["step_index"] || length(acc)
            text_blocks =
              case rec["content"] do
                c when is_binary(c) ->
                  trimmed = String.trim(c)

                  if trimmed == "" do
                    []
                  else
                    [%{type: "text", text: Adapter.truncate(trimmed, Adapter.max_text_chars())}]
                  end

                _ ->
                  []
              end

            raw_calls = if is_list(rec["tool_calls"]), do: rec["tool_calls"], else: []

            {tool_blocks, next_q} =
              raw_calls
              |> Enum.with_index()
              |> Enum.reduce({[], pending_q}, fn {tc, idx}, {t_acc, q} ->
                call_id = "agy-tc-#{step}-#{idx}"
                name = to_string(tc["name"] || "tool")
                # Always track every call_id in pending_q so subsequent GENERIC
                # results stay aligned 1-to-1, even if we hide noisy internal calls.
                q2 = :queue.in(call_id, q)

                if name == "update_steps" do
                  {t_acc, q2}
                else
                  args_map = if is_map(tc["args"]), do: tc["args"], else: %{}

                  block = %{
                    type: "tool_call",
                    id: call_id,
                    name: name,
                    summary: Adapter.summarize_tool(name, args_map),
                    args: format_args(args_map),
                    output: nil,
                    done: false
                  }

                  {[block | t_acc], q2}
                end
              end)
              |> then(fn {rev_blocks, q} -> {Enum.reverse(rev_blocks), q} end)

            blocks = text_blocks ++ tool_blocks

            if blocks == [] do
              {acc, next_q}
            else
              msg = %{
                id: "agy-a-#{step}",
                role: "assistant",
                ts: rec["created_at"],
                blocks: blocks
              }

              {[msg | acc], next_q}
            end

          %{"type" => "GENERIC", "content" => content} when is_binary(content) ->
            case :queue.out(pending_q) do
              {{:value, call_id}, rest_q} ->
                cleaned = clean_generic_output(content)
                updated_acc = attach_tool_output(acc, call_id, cleaned)
                {updated_acc, rest_q}

              {:empty, _} ->
                {acc, pending_q}
            end

          %{"type" => "ERROR_MESSAGE", "error" => err} = rec when is_binary(err) ->
            trimmed = String.trim(err)

            if trimmed == "" do
              {acc, pending_q}
            else
              msg = %{
                id: "agy-e-#{rec["step_index"] || length(acc)}",
                role: "system",
                ts: rec["created_at"],
                blocks: [%{type: "text", text: Adapter.truncate(trimmed, 600)}]
              }

              {[msg | acc], pending_q}
            end

          _ ->
            {acc, pending_q}
        end
      end)

    merged =
      messages_rev
      |> Enum.reverse()
      |> Adapter.merge_assistant_turns()

    {:ok, merged}
  end

  # --- Pure Helpers (also unit-tested) ---

  @doc false
  def extract_user_text(nil), do: ""

  def extract_user_text(content) when is_binary(content) do
    case Regex.run(@user_req_re, content) do
      [_, inner] -> String.trim(inner)
      _ -> String.trim(content)
    end
  end

  @doc false
  def extract_id_from_lsof(lsof_output) when is_binary(lsof_output) do
    lines = String.split(lsof_output, "\n", trim: true)

    Enum.find_value(lines, fn line ->
      case Regex.run(@presence_re, line) do
        [_, id] -> id
        _ -> nil
      end
    end) ||
      Enum.find_value(lines, fn line ->
        case Regex.run(@conv_db_re, line) do
          [_, id] -> id
          _ -> nil
        end
      end)
  end

  @doc false
  def extract_id_from_argv(argv) when is_list(argv) do
    extract_argv_loop(argv)
  end

  def extract_id_from_argv(_), do: nil

  defp extract_argv_loop([]), do: nil

  defp extract_argv_loop(["--conversation=" <> id | rest]) do
    if valid_uuid?(id), do: id, else: extract_argv_loop(rest)
  end

  defp extract_argv_loop([flag, id | rest])
       when flag in ["--conversation", "-r", "--resume"] do
    if valid_uuid?(id), do: id, else: extract_argv_loop(rest)
  end

  defp extract_argv_loop([_ | rest]), do: extract_argv_loop(rest)

  defp valid_uuid?(s) when is_binary(s), do: Regex.match?(@uuid_re, String.trim(s))
  defp valid_uuid?(_), do: false

  # --- Locator Implementation ---

  defp locate_from_herdr_session(%{"kind" => "path", "value" => path} = sess)
       when is_binary(path) and path != "" do
    expanded = Path.expand(path)

    if File.regular?(expanded) do
      {:ok, %{session_id: sess["id"] || Path.basename(Path.dirname(expanded)), path: expanded}}
    else
      :pending
    end
  end

  defp locate_from_herdr_session(%{"kind" => "id", "value" => id})
       when is_binary(id) and id != "" do
    if valid_uuid?(id) do
      resolve_transcript_for_id(id)
    else
      :none
    end
  end

  defp locate_from_herdr_session(_), do: :none

  defp locate_from_process_info(%{"foreground_processes" => procs}) when is_list(procs) do
    agy_proc =
      Enum.find(procs, fn p ->
        name = String.downcase(to_string(p["name"] || p["argv0"] || ""))
        name in ["agy", "antigravity", "antigravity-cli"]
      end)

    case agy_proc do
      %{"pid" => pid} = proc when is_integer(pid) and pid > 0 ->
        id = lookup_id_via_lsof(pid) || extract_id_from_argv(proc["argv"])

        if is_binary(id) do
          resolve_transcript_for_id(id)
        else
          :pending
        end

      _ ->
        {:error, "当前终端前台未运行 agy 进程"}
    end
  end

  defp locate_from_process_info(_), do: {:error, "无法获取 agy 进程信息"}

  defp lookup_id_via_lsof(pid) do
    case System.cmd("lsof", ["-Fn", "-p", Integer.to_string(pid)], stderr_to_stdout: true) do
      {out, 0} -> extract_id_from_lsof(out)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp resolve_transcript_for_id(id) do
    path =
      Path.join([
        System.user_home!(),
        ".gemini",
        "antigravity-cli",
        "brain",
        id,
        ".system_generated",
        "logs",
        "transcript.jsonl"
      ])

    if File.regular?(path) do
      {:ok, %{session_id: id, path: path}}
    else
      :pending
    end
  end

  # --- Tool Call Pairing & Formatting ---

  defp attach_tool_output([], _call_id, _output), do: []

  defp attach_tool_output([%{role: "assistant", blocks: blocks} = msg | rest], call_id, output) do
    if Enum.any?(blocks, fn b -> b[:id] == call_id end) do
      updated_blocks =
        Enum.map(blocks, fn
          %{id: ^call_id} = b -> %{b | output: output, done: true}
          other -> other
        end)

      [%{msg | blocks: updated_blocks} | rest]
    else
      [msg | attach_tool_output(rest, call_id, output)]
    end
  end

  defp attach_tool_output([other | rest], call_id, output) do
    [other | attach_tool_output(rest, call_id, output)]
  end

  defp clean_generic_output(content) do
    content
    |> String.split("\n")
    |> Enum.drop_while(fn line ->
      String.starts_with?(line, "Created At:") or String.starts_with?(line, "Completed At:")
    end)
    |> Enum.join("\n")
    |> Adapter.truncate(Adapter.max_tool_output_chars())
  end

  defp format_args(map) when map_size(map) == 0, do: nil

  defp format_args(map) do
    map
    |> Enum.map(fn {k, v} ->
      val =
        case v do
          s when is_binary(s) ->
            case Jason.decode(s) do
              {:ok, unquoted} when is_binary(unquoted) -> unquoted
              _ -> s
            end

          other ->
            inspect(other)
        end

      "#{k}: #{val}"
    end)
    |> Enum.join("\n")
    |> Adapter.truncate(Adapter.max_tool_args_chars())
  end

  defp decode_json_line(line) do
    case Jason.decode(line) do
      {:ok, map} when is_map(map) -> map
      _ -> nil
    end
  end
end
