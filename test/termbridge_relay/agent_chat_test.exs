defmodule TermbridgeRelay.AgentChatTest do
  use ExUnit.Case, async: true

  alias TermbridgeRelay.AgentChat.Adapter
  alias TermbridgeRelay.AgentChat.Adapters.{Agy, Codex}

  test "Adapter.for_agent routes AGY and Codex cleanly" do
    assert Adapter.for_agent("agy") == Agy
    assert Adapter.for_agent("antigravity-cli") == Agy
    assert Adapter.for_agent("codex") == Codex
    assert Adapter.for_agent("bash") == nil
    assert Adapter.for_agent(nil) == nil
  end

  test "Agy extracts conversation ID from lsof presence lock and argv" do
    uuid = "60505a3f-f7c8-4444-8841-fc7646ce67bd"

    lsof = """
    p92051
    f12
    n/Users/me/.gemini/antigravity-cli/conversations/11111111-1111-1111-1111-111111111111.db-shm
    f95
    n/Users/me/.gemini/antigravity-cli/presence/#{uuid}.lock
    """

    assert Agy.extract_id_from_lsof(lsof) == uuid

    assert Agy.extract_id_from_argv(["agy", "--conversation=#{uuid}"]) == uuid
    assert Agy.extract_id_from_argv(["agy", "-r", uuid]) == uuid
    assert Agy.extract_id_from_argv(["agy", "--dangerously-skip-permissions"]) == nil
  end

  test "Agy decodes USER_INPUT, PLANNER_RESPONSE, pairs GENERIC tool outputs, and skips thinking" do
    lines = [
      Jason.encode!(%{
        "step_index" => 1,
        "type" => "USER_INPUT",
        "created_at" => "2026-12-09T00:00:00Z",
        "content" => "<USER_REQUEST>\n帮我跑一下测试\n</USER_REQUEST>\n<ADDITIONAL_METADATA>ignored</ADDITIONAL_METADATA>"
      }),
      Jason.encode!(%{
        "step_index" => 2,
        "type" => "PLANNER_RESPONSE",
        "created_at" => "2026-12-09T00:00:01Z",
        "thinking" => "secret internal reasoning should never appear",
        "tool_calls" => [
          %{
            "name" => "run_command",
            "args" => %{"toolSummary" => "Run ExUnit tests", "CommandLine" => "mix test"}
          }
        ]
      }),
      Jason.encode!(%{
        "step_index" => 3,
        "type" => "GENERIC",
        "content" => "Created At: 2026-12-09T00:00:01+08:00\nCompleted At: 2026-12-09T00:00:02+08:00\n43 passed"
      }),
      Jason.encode!(%{
        "step_index" => 4,
        "type" => "PLANNER_RESPONSE",
        "created_at" => "2026-12-09T00:00:03Z",
        "content" => "测试全部通过了！"
      })
    ]

    assert {:ok, [user_msg, asst_msg]} = Agy.decode(lines, "test-id")
    assert user_msg.role == "user"
    assert [%{type: "text", text: "帮我跑一下测试"}] = user_msg.blocks

    assert asst_msg.role == "assistant"
    assert [tc_block, text_block] = asst_msg.blocks
    assert tc_block.type == "tool_call"
    assert tc_block.name == "run_command"
    assert tc_block.summary == "run_command · Run ExUnit tests"
    assert tc_block.done == true
    assert tc_block.output == "43 passed"
    assert text_block == %{type: "text", text: "测试全部通过了！"}
    refute Jason.encode!(asst_msg) =~ "secret internal reasoning"
  end

  test "Codex verifies session_meta, filters injected context, and pairs function calls" do
    sid = "01a24bcc-ca8b-7c91-9f28-3e0b90be0b5a"

    lines = [
      Jason.encode!(%{"type" => "session_meta", "payload" => %{"id" => sid}}),
      Jason.encode!(%{
        "type" => "response_item",
        "payload" => %{"type" => "message", "role" => "developer", "content" => [%{"type" => "input_text", "text" => "system prompt"}]}
      }),
      Jason.encode!(%{
        "type" => "response_item",
        "payload" => %{
          "type" => "message",
          "role" => "user",
          "content" => [
            %{"type" => "input_text", "text" => "<environment_context>\n<cwd>/tmp</cwd>\n</environment_context>"},
            %{"type" => "input_text", "text" => "列出当前目录文件"}
          ]
        }
      }),
      Jason.encode!(%{
        "type" => "response_item",
        "payload" => %{
          "type" => "function_call",
          "call_id" => "call_1",
          "name" => "shell_command",
          "arguments" => Jason.encode!(%{"command" => "ls -la"})
        }
      }),
      Jason.encode!(%{
        "type" => "response_item",
        "payload" => %{
          "type" => "function_call_output",
          "call_id" => "call_1",
          "output" => "README.md\nmix.exs"
        }
      }),
      Jason.encode!(%{
        "type" => "response_item",
        "payload" => %{
          "type" => "message",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => "目录里有两个文件：`README.md` 和 `mix.exs`。"}]
        }
      })
    ]

    assert {:ok, [user_msg, asst_msg]} = Codex.decode(lines, sid)
    assert user_msg.role == "user"
    assert [%{type: "text", text: "列出当前目录文件"}] = user_msg.blocks

    assert asst_msg.role == "assistant"
    assert [tc, reply] = asst_msg.blocks
    assert tc.type == "tool_call"
    assert tc.name == "shell_command"
    assert tc.done == true
    assert tc.output == "README.md\nmix.exs"
    assert reply.text =~ "README.md"

    # Mismatched session_id must fail explicitly
    assert {:error, _} = Codex.decode(lines, "wrong-session-id")
  end
end
