defmodule TermbridgeRelay.AgentChat.Adapter do
  @moduledoc """
  Unified Behaviour (Adapter Pattern) for mapping provider-specific local Agent
  transcript files (AGY, Codex, and future providers) into one normalized,
  bounded chat timeline for mobile clients.

  Every adapter:
    * `provider/0` — canonical provider name (`"agy"`, `"codex"`, ...)
    * `locate/2`   — deterministically resolves `{:ok, %{session_id, path}}`,
                     `:pending` (agent running, first turn not written yet),
                     or `{:error, reason}` (explicit degradation, never guesses)
    * `decode/2`   — parses JSONL lines into normalized messages, verifying
                     the transcript's self-reported session ID when applicable.
  """

  @type location ::
          {:ok, %{session_id: String.t(), path: String.t()}}
          | :pending
          | {:error, String.t()}

  @type message :: %{
          required(:id) => String.t(),
          required(:role) => String.t(),
          required(:ts) => String.t() | nil,
          required(:blocks) => [map()]
        }

  @callback provider() :: String.t()
  @callback locate(pane_ctx :: map(), herdr_socket :: String.t()) :: location()
  @callback decode(lines :: [String.t()], session_id :: String.t()) ::
              {:ok, [message()]} | {:error, String.t()}

  alias TermbridgeRelay.AgentChat.Adapters.{Agy, Codex}

  @max_text_chars 16_000
  @max_tool_args_chars 360
  @max_tool_output_chars 520

  @doc "Resolves the adapter module for a Herdr agent identifier (or nil if unsupported)."
  @spec for_agent(String.t() | nil) :: module() | nil
  def for_agent(nil), do: nil

  def for_agent(raw) when is_binary(raw) do
    case raw |> String.trim() |> String.downcase() do
      a when a in ["agy", "antigravity", "antigravity-cli"] -> Agy
      "codex" -> Codex
      _ -> nil
    end
  end

  def for_agent(_), do: nil

  @doc "Truncates text cleanly to a bounded character length for mobile transport."
  @spec truncate(String.t() | nil, pos_integer()) :: String.t()
  def truncate(nil, _max), do: ""

  def truncate(str, max) when is_binary(str) and max > 3 do
    trimmed = String.trim(str)

    if String.length(trimmed) <= max do
      trimmed
    else
      String.slice(trimmed, 0, max - 1) <> "…"
    end
  end

  def max_text_chars, do: @max_text_chars
  def max_tool_args_chars, do: @max_tool_args_chars
  def max_tool_output_chars, do: @max_tool_output_chars

  @doc """
  Merges adjacent `"assistant"` messages into a single cohesive turn so multi-step
  tool runs appear as one clean assistant bubble with chronological text + tool chips.
  """
  @spec merge_assistant_turns([map()]) :: [map()]
  def merge_assistant_turns(messages) when is_list(messages) do
    messages
    |> Enum.reduce([], fn msg, acc ->
      case {msg, acc} do
        {%{role: "assistant", blocks: blocks}, [%{role: "assistant"} = prev | rest]} ->
          merged = %{
            prev
            | blocks: prev.blocks ++ blocks,
              ts: msg.ts || prev.ts
          }

          [merged | rest]

        _ ->
          [msg | acc]
      end
    end)
    |> Enum.reverse()
  end

  @doc "Formats a concise single-line summary for a tool call based on its name and args."
  @spec summarize_tool(String.t(), map() | String.t() | nil) :: String.t()
  def summarize_tool(name, args) when is_binary(name) do
    parsed =
      cond do
        is_map(args) ->
          args

        is_binary(args) ->
          case Jason.decode(args) do
            {:ok, m} when is_map(m) -> m
            _ -> %{}
          end

        true ->
          %{}
      end

    detail =
      first_present(parsed, [
        "toolSummary",
        "Description",
        "CommandLine",
        "command",
        "cmd",
        "Path",
        "path",
        "file_path",
        "query",
        "url",
        "Prompt"
      ])

    cleaned =
      case detail do
        nil ->
          ""

        val ->
          val
          |> unquote_json_string()
          |> String.replace(~r/\s+/, " ")
          |> String.trim()
          |> truncate(72)
      end

    if cleaned == "" do
      name
    else
      "#{name} · #{cleaned}"
    end
  end

  defp first_present(map, keys) do
    Enum.find_value(keys, fn k ->
      case Map.get(map, k) do
        v when is_binary(v) and v != "" -> v
        _ -> nil
      end
    end)
  end

  defp unquote_json_string(str) do
    case Jason.decode(str) do
      {:ok, s} when is_binary(s) -> s
      _ -> str
    end
  end
end
