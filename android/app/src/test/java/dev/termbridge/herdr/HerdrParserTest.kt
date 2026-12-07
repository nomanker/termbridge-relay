package dev.termbridge.herdr

import dev.termbridge.herdr.herdr.HerdrParser
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

class HerdrParserTest {
    @Test
    fun parsesSnapshotWorkspacesPanesAndAgents() {
        val json = JSONObject(
            """
            {
              "id": "m1",
              "ok": true,
              "result": {
                "snapshot": {
                  "protocol": 2,
                  "workspaces": [
                    {"workspace_id": "w1", "label": "termbridge-relay"}
                  ],
                  "panes": [
                    {
                      "pane_id": "w1:p1",
                      "workspace_id": "w1",
                      "title": "Claude Code",
                      "cwd": "/Users/dev/workspace/termbridge-relay",
                      "display_agent": "claude",
                      "agent_status": "working",
                      "revision": 42
                    }
                  ],
                  "agents": [
                    {
                      "pane_id": "w1:p1",
                      "name": "Refactor Relay",
                      "agent": "claude",
                      "agent_status": "working"
                    }
                  ],
                  "layouts": [
                    {
                      "panes": [
                        {"pane_id": "w1:p1", "rect": {"width": 120, "height": 40}}
                      ]
                    }
                  ]
                }
              }
            }
            """.trimIndent()
        )

        val snap = HerdrParser.parseSnapshot(json)
        assertEquals(2, snap.protocol)
        assertEquals(1, snap.workspaces.size)
        assertEquals("termbridge-relay", snap.workspaces[0].label)
        val pane = snap.workspaces[0].panes[0]
        assertEquals("w1:p1", pane.paneId)
        assertEquals("Refactor Relay", pane.title)
        assertEquals("claude", pane.agent)
        assertEquals("working", pane.status)
        assertEquals(120, pane.cols)
        assertEquals(40, pane.rows)
        assertEquals(42L, pane.revision)
        assertEquals("…/workspace/termbridge-relay", pane.shortCwd)
    }

    @Test
    fun parsesPaneReadResponse() {
        val json = JSONObject(
            """
            {
              "id": "m2",
              "ok": true,
              "result": {
                "read": {
                  "text": "hello world\n",
                  "revision": 99
                }
              }
            }
            """.trimIndent()
        )
        val read = HerdrParser.parsePaneRead(json)
        assertEquals("hello world\n", read.text)
        assertEquals(99L, read.revision)
    }
}
