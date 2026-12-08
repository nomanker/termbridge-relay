defmodule TermbridgeRelay.AgentChat.Adapters.Codex do
  @moduledoc """
  OpenAI Codex CLI rollout JSONL adapter.

  Deterministic session locator:
    1. Herdr `agent_session`:
       - `kind == "path"` -> direct file path.
       - `kind == "id"`   -> search `~/.codex/sessions/*/*/*/*<id>*.jsonl` and verify
                             the file's `session_meta` reports the exact same ID.
    2. If `agent_session` is known or Codex is starting and no file exists yet -> `:pending`.
  """

  @behaviour TermbridgeRelay.AgentChat.Adapter

  alias TermbridgeRelay.AgentChat.Adapter

  @injected_prefixes [
    "<environment_context>",
    "<AGENTS.md",
    "<permissions instructions>",
    "<collaboration_mode>",
    "<turn_aborted>",
    "# AGENTS.md instructions"
  ]

  @codex_rollout_re ~r/(\/.+\/\.codex\/sessions\/[^\n]+\.jsonl)$/

  @impl true
  def provider, do: "codex"

  @impl true
  def locate(pane_ctx, _herdr_socket) do
    case pane_ctx[:agent_session] do
      %{"kind" => "path", "value" => path} = sess when is_binary(path) and path != "" ->
        expanded = Path.expand(path)

        if File.regular?(expanded) do
          {:ok, %{session_id: sess["id"] || Path.basename(expanded, ".jsonl"), path: expanded}}
        else
          :pending
        end

      %{"kind" => "id", "value" => id} when is_binary(id) and id != "" ->
        find_verified_rollout(id)

      _ ->
        locate_from_process_info(pane_ctx[:process_info])
    end
  end

  @impl true
  def decode(lines, expected_session_id) when is_list(lines) do
    with :ok <- verify_session_meta(lines, expected_session_id) do
      {messages_rev, _idx} =
        Enum.reduce(lines, {[], 0}, fn line, {acc, idx} ->
          case decode_json_line(line) do
            %{"type" => "response_item", "payload" => %{"type" => "message"} = p} = rec ->
              case decode_message(p, rec["timestamp"], idx) do
                nil -> {acc, idx + 1}
                msg -> {[msg | acc], idx + 1}
              end

            %{"type" => "response_item", "payload" => %{"type" => tc_type} = p} = rec
            when tc_type in ["function_call", "custom_tool_call"] ->
              call_id = to_string(p["call_id"] || p["id"] || "codex-tc-#{idx}")
              name = to_string(p["name"] || "tool")
              raw_args = p["arguments"] || p["input"]

              block = %{
                type: "tool_call",
                id: call_id,
                name: name,
                summary: Adapter.summarize_tool(name, raw_args),
                args: format_codex_args(raw_args),
                output: nil,
                done: p["status"] == "completed"
              }

              msg = %{
                id: "codex-tc-#{idx}",
                role: "assistant",
                ts: rec["timestamp"],
                blocks: [block]
              }

              {[msg | acc], idx + 1}

            %{"type" => "response_item", "payload" => %{"type" => out_type} = p}
            when out_type in ["function_call_output", "custom_tool_call_output"] ->
              call_id = to_string(p["call_id"] || "")
              output = format_codex_output(p["output"])

              updated =
                if call_id != "" do
                  attach_tool_output(acc, call_id, output)
                else
                  acc
                end

              {updated, idx + 1}

            _ ->
              {acc, idx + 1}
          end
        end)

      merged =
        messages_rev
        |> Enum.reverse()
        |> Adapter.merge_assistant_turns()

      {:ok, merged}
    end
  end

  # --- Verification & Locator ---

  defp locate_from_process_info(%{"foreground_processes" => procs}) when is_list(procs) do
    codex_proc =
      Enum.find(procs, fn p ->
        name = String.downcase(to_string(p["name"] || p["argv0"] || ""))
        name == "codex" or String.contains?(String.downcase(to_string(p["cmdline"] || "")), "codex")
      end)

    case codex_proc do
      %{"pid" => pid} when is_integer(pid) and pid > 0 ->
        case lookup_rollout_via_lsof(pid) do
          {:ok, path} ->
            sid = read_session_meta_id(path) || Path.basename(path, ".jsonl")
            {:ok, %{session_id: sid, path: path}}

          :none ->
            {:error, "Herdr 未上报该 Codex 会话的 agent_session（可在该 Mac 运行 herdr integration install codex）"}
        end

      _ ->
        {:error, "Herdr 未上报该 Codex 会话的 agent_session（可在该 Mac 运行 herdr integration install codex）"}
    end
  end

  defp locate_from_process_info(_) do
    {:error, "Herdr 未上报该 Codex 会话的 agent_session（可在该 Mac 运行 herdr integration install codex）"}
  end

  defp lookup_rollout_via_lsof(pid) do
    case System.cmd("lsof", ["-Fn", "-p", Integer.to_string(pid)], stderr_to_stdout: true) do
      {out, 0} ->
        out
        |> String.split("\n", trim: true)
        |> Enum.find_value(:none, fn line ->
          case Regex.run(@codex_rollout_re, line) do
            [_, path] -> if File.regular?(path), do: {:ok, path}, else: nil
            _ -> nil
          end
        end)

      _ ->
        :none
    end
  rescue
    _ -> :none
  end

  defp read_session_meta_id(path) do
    case File.open(path, [:read, :utf8]) do
      {:ok, io} ->
        try do
          first_lines = for _ <- 1..5, line = IO.read(io, :line), is_binary(line), do: line

          Enum.find_value(first_lines, fn line ->
            case decode_json_line(line) do
              %{"type" => "session_meta", "payload" => p} when is_map(p) -> p["id"] || p["session_id"]
              _ -> nil
            end
          end)
        after
          File.close(io)
        end

      _ ->
        nil
    end
  end

  defp find_verified_rollout(id) do
    # Strictly avoid wildcards from untrusted ID characters.
    if Regex.match?(~r/\A[a-zA-Z0-9_-]{8,128}\z/, id) do
      pattern =
        Path.join([
          System.user_home!(),
          ".codex",
          "sessions",
          "*",
          "*",
          "*",
          "*#{id}*.jsonl"
        ])

      candidates = Path.wildcard(pattern)

      case Enum.find(candidates, &file_matches_session_id?(&1, id)) do
        nil ->
          if candidates == [], do: :pending, else: {:error, "Codex 会话文件校验失败"}

        path ->
          {:ok, %{session_id: id, path: path}}
      end
    else
      {:error, "无效的 Codex session_id"}
    end
  end

  defp file_matches_session_id?(path, expected_id) do
    case File.open(path, [:read, :utf8]) do
      {:ok, io} ->
        try do
          first_lines =
            for _ <- 1..5,
                line = IO.read(io, :line),
                is_binary(line),
                do: line

          verify_session_meta(first_lines, expected_id) == :ok
        after
          File.close(io)
        end

      _ ->
        false
    end
  end

  @doc false
  def verify_session_meta(_lines, nil), do: :ok
  def verify_session_meta(_lines, ""), do: :ok

  def verify_session_meta(lines, expected_id) do
    found_id =
      Enum.find_value(lines, fn line ->
        case decode_json_line(line) do
          %{"type" => "session_meta", "payload" => p} when is_map(p) ->
            p["id"] || p["session_id"]

          _ ->
            nil
        end
      end)

    cond do
      is_nil(found_id) -> :ok
      found_id == expected_id -> :ok
      true -> {:error, "Codex 记录文件 session_id 不匹配"}
    end
  end

  # --- Message Decoding ---

  defp decode_message(%{"role" => role, "content" => content} = p, ts, idx)
       when role in ["user", "assistant"] do
    texts = extract_content_texts(content)

    filtered =
      if role == "user" do
        Enum.reject(texts, &injected_user_context?/1)
      else
        texts
      end

    joined = filtered |> Enum.join("\n\n") |> String.trim()

    if joined == "" do
      nil
    else
      %{
        id: to_string(p["id"] || "codex-#{role}-#{idx}"),
        role: role,
        ts: ts,
        blocks: [%{type: "text", text: Adapter.truncate(joined, Adapter.max_text_chars())}]
      }
    end
  end

  defp decode_message(_, _, _), do: nil

  defp extract_content_texts(content) when is_binary(content) do
    t = String.trim(content)
    if t == "", do: [], else: [t]
  end

  defp extract_content_texts(content) when is_list(content) do
    Enum.flat_map(content, fn
      %{"type" => type, "text" => text}
      when type in ["input_text", "output_text", "text"] and is_binary(text) ->
        t = String.trim(text)
        if t == "", do: [], else: [t]

      _ ->
        []
    end)
  end

  defp extract_content_texts(_), do: []

  defp injected_user_context?(text) do
    Enum.any?(@injected_prefixes, &String.starts_with?(text, &1))
  end

  defp attach_tool_output([], _call_id, _output), do: []

  defp attach_tool_output([%{role: "assistant", blocks: blocks} = msg | rest], call_id, output) do
    if Enum.any?(blocks, fn b -> b[:id] == call_id end) do
      updated =
        Enum.map(blocks, fn
          %{id: ^call_id} = b -> %{b | output: output, done: true}
          other -> other
        end)

      [%{msg | blocks: updated} | rest]
    else
      [msg | attach_tool_output(rest, call_id, output)]
    end
  end

  defp attach_tool_output([other | rest], call_id, output) do
    [other | attach_tool_output(rest, call_id, output)]
  end

  defp format_codex_args(nil), do: nil

  defp format_codex_args(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, map} when is_map(map) ->
        map
        |> Enum.map(fn {k, v} -> "#{k}: #{if is_binary(v), do: v, else: inspect(v)}" end)
        |> Enum.join("\n")
        |> Adapter.truncate(Adapter.max_tool_args_chars())

      _ ->
        Adapter.truncate(raw, Adapter.max_tool_args_chars())
    end
  end

  defp format_codex_args(other) do
    other |> inspect() |> Adapter.truncate(Adapter.max_tool_args_chars())
  end

  defp format_codex_output(raw) when is_binary(raw) do
    Adapter.truncate(raw, Adapter.max_tool_output_chars())
  end

  defp format_codex_output(raw) when is_map(raw) do
    (raw["output"] || Jason.encode!(raw))
    |> to_string()
    |> Adapter.truncate(Adapter.max_tool_output_chars())
  end

  defp format_codex_output(_), do: ""

  defp decode_json_line(line) do
    case Jason.decode(line) do
      {:ok, map} when is_map(map) -> map
      _ -> nil
    end
  end
end
