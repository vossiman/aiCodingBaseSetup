import os
import sqlite3
import tempfile
import unittest
from datetime import UTC, datetime
from pathlib import Path
from unittest import mock

from lib.kanban_work.adapters import ClaudeCodexAdapter, CursorAdapter
from lib.kanban_work.events import EventIngestor
from lib.kanban_work.queue import LifecycleQueue
from lib.kanban_work.schema import BridgeError
from lib.kanban_work.store import MAX_QUEUE_ROWS, Store
from tests.python.test_kanban_work_adapters import Clock


class CursorRoundTwentyThreeTests(unittest.TestCase):
    VERSION = "2026.09.10-fd3934a"

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.checkout = self.root / "checkout"
        self.checkout.mkdir()
        self.state = self.root / "state" / "kanban-work.sqlite3"
        self.env = mock.patch.dict(os.environ, {
            "KANBAN_URL": "http://127.0.0.1:8765",
            "KANBAN_TEST_TOKEN": "fixture-only-token",
            "AICODINGSETUP_SKIP_NETWORK": "1",
        }, clear=False)
        self.env.start()
        self.clock = Clock()
        self.store = Store(self.state, now=self.clock)
        self.queue = LifecycleQueue(self.store, now=self.clock)
        self.ingress = EventIngestor(
            self.store, self.queue, now=self.clock, synchronous=False,
            derive_repo=lambda checkout: None,
        )
        self.adapter = CursorAdapter(
            self.store, self.ingress, now=self.clock,
            instructions_provider=lambda harness: "Kanban workflow",
        )

    def tearDown(self):
        self.store.close()
        self.env.stop()
        self.temp.cleanup()

    def payload(self, event, *, generation="gen-a", **extra):
        return {
            "conversation_id": "conv-a",
            "generation_id": generation,
            "cursor_version": self.VERSION,
            "hook_event_name": event,
            "workspace_roots": [str(self.checkout)],
            "cwd": str(self.checkout),
            **extra,
        }

    def start(self, **extra):
        fields = {
            "session_id": "conv-a", "is_background_agent": False,
            "composer_mode": "agent", **extra,
        }
        return self.adapter.adapt("sessionStart", self.payload("sessionStart", **fields))

    def test_delayed_pre_does_not_overwrite_live_call_generation(self):
        old = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r23-marker"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r23-marker",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r23-marker",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r23-marker",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r23-marker",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r23-marker",
            kanban_work_handle=old["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p2", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r23-marker",
            kanban_work_handle=resumed["handle"],
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r23-marker",
            kanban_work_handle=old["handle"],
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r23-marker",
            kanban_work_handle=old["handle"],
        ))
        self.assertTrue(self.store.tool_operation(resumed["handle"], "t")["active"])

    def test_resumed_child_accepts_inherited_parent_handle(self):
        old = self.start(
            generation="g", transcript_path="/tmp/cursor-r23-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r23-old",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-r23-old",
        ))
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r23-new",
            kanban_work_handle=old["handle"],
        ))
        child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="p2", subagent_id="child",
            subagent_type="generalPurpose", task="y",
            parent_conversation_id="conv-a", tool_call_id="c2",
            subagent_model="m", is_parallel_worker=False,
            transcript_path="/tmp/cursor-r23-new",
            kanban_work_handle=old["handle"],
        )).lifecycle
        started = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p2", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r23-new", subagent_id="child",
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(started.output["permission"], "allow")
        self.assertTrue(self.store.tool_operation(child["handle"], "t")["active"])
        prompt = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="child",
            attachments=[], transcript_path="/tmp/cursor-r23-new",
            subagent_id="child", kanban_work_handle=old["handle"],
        ))
        self.assertEqual(prompt.lifecycle["handle"], child["handle"])

    def test_interrupted_resume_rejects_the_ended_prompt(self):
        old = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r23-tx"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r23-tx",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-r23-tx",
        ))
        dummy = self.store.start_execution(
            "codex", "dummy-r23", None, "run-dummy",
            "11111111-1111-4111-8111-111111111111",
            str(self.checkout), True,
        )
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        stamp = datetime.now(UTC).isoformat()
        for index in range(MAX_QUEUE_ROWS):
            db.execute(
                "INSERT INTO queue(handle,run_generation,kind,payload,"
                "operation_id,observed_at,created_at) VALUES(?,?,?,?,?,?,?)",
                (dummy.handle, "run-dummy", "stop", "{}",
                 f"r23-{index}", stamp, stamp),
            )
        db.commit()
        db.close()
        with self.assertRaisesRegex(BridgeError, "queue is full"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="p2", prompt="resume",
                attachments=[], transcript_path="/tmp/cursor-r23-new",
                kanban_work_handle=old["handle"],
            ))
        current = self.store.current_execution("cursor", "conv-a", None)
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        with self.assertRaisesRegex(BridgeError, "ended generation"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="conv-a", prompt="late",
                attachments=[], transcript_path="/tmp/cursor-r23-tx",
            ))
        recovered = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r23-new",
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(recovered.lifecycle["handle"], current.handle)

    def test_retained_predecessor_does_not_reuse_cleaned_handle(self):
        first = self.start(
            generation="g", transcript_path="/tmp/cursor-r23-reuse"
        ).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r23-reuse",
        ))
        second = self.start(
            generation="g", transcript_path="/tmp/cursor-r23-reuse"
        ).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r23-reuse",
        ))
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue WHERE handle=?", (second["handle"],))
        db.commit()
        db.close()
        self.clock.advance(days=8)
        self.store.cleanup(self.clock())
        restarted = self.start(
            generation="g", transcript_path="/tmp/cursor-r23-reuse"
        )
        self.assertNotEqual(restarted.lifecycle["handle"], first["handle"])
        self.assertNotEqual(restarted.lifecycle["handle"], second["handle"])

    def test_codex_ended_child_is_not_retained_with_live_parent(self):
        adapter = ClaudeCodexAdapter(
            self.store, self.ingress, now=self.clock,
            version_provider=lambda harness: "0.154.0",
            instructions_provider=lambda harness: "Kanban workflow",
        )
        parent = adapter.adapt("codex", "SessionStart", {
            "session_id": "sess", "hook_event_name": "SessionStart",
            "source": "startup", "cwd": str(self.checkout),
        })
        adapter.adapt("codex", "UserPromptSubmit", {
            "session_id": "sess", "hook_event_name": "UserPromptSubmit",
            "turn_id": "turn-1", "prompt": "a", "cwd": str(self.checkout),
        })
        child = adapter.adapt("codex", "SubagentStart", {
            "session_id": "sess", "hook_event_name": "SubagentStart",
            "turn_id": "turn-1", "agent_id": "child", "agent_type": "general",
            "cwd": str(self.checkout),
        })
        adapter.adapt("codex", "SubagentStop", {
            "session_id": "sess", "hook_event_name": "SubagentStop",
            "turn_id": "turn-1", "agent_id": "child", "agent_type": "general",
            "cwd": str(self.checkout),
        })
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        self.clock.advance(days=8)
        self.store.cleanup(self.clock())
        self.assertIsNone(self.store.get_execution(child.lifecycle["handle"]))
        replay = adapter.adapt("codex", "SubagentStart", {
            "session_id": "sess", "hook_event_name": "SubagentStart",
            "turn_id": "turn-1", "agent_id": "child", "agent_type": "general",
            "cwd": str(self.checkout),
        })
        self.assertEqual(
            self.store.get_execution(replay.lifecycle["handle"]).state, "active"
        )
        self.assertEqual(
            self.store.get_execution(parent.lifecycle["handle"]).state, "active"
        )
