import os
import sqlite3
import tempfile
import unittest
from datetime import UTC, datetime
from pathlib import Path
from unittest import mock

from lib.kanban_work.adapters import CursorAdapter
from lib.kanban_work.events import EventIngestor
from lib.kanban_work.queue import LifecycleQueue
from lib.kanban_work.schema import BridgeError
from lib.kanban_work.store import MAX_QUEUE_ROWS, Store
from tests.python.test_kanban_work_adapters import Clock


class CursorRoundTwentyTwoTests(unittest.TestCase):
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

    def test_uncorrelated_completion_does_not_close_resumed_call(self):
        old = self.start(
            generation="g", transcript_path="/tmp/cursor-r22-fallback"
        ).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="uncaptured", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r22-fallback",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r22-fallback",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r22-fallback",
            kanban_work_handle=old["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p2", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r22-fallback",
            kanban_work_handle=resumed["handle"],
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="uncaptured", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r22-fallback",
        ))
        self.assertTrue(self.store.tool_operation(resumed["handle"], "t")["active"])

    def test_sole_child_receipt_rejects_ended_parent_evidence(self):
        old = self.start(
            generation="g", transcript_path="/tmp/cursor-r22-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r22-old",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-r22-old",
        ))
        live = self.start(
            generation="g", transcript_path="/tmp/cursor-r22-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r22-new",
        ))
        child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g", subagent_id="child",
            subagent_type="generalPurpose", task="y",
            parent_conversation_id="conv-a", tool_call_id="c2",
            subagent_model="m", is_parallel_worker=False,
            transcript_path="/tmp/cursor-r22-new",
            kanban_work_handle=live["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r22-new", subagent_id="child",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r22-old", subagent_id="child",
            kanban_work_handle=old["handle"],
        ))
        self.assertTrue(self.store.tool_operation(child["handle"], "t")["active"])
        with self.assertRaisesRegex(BridgeError, "active parent"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="g", prompt="old",
                attachments=[], transcript_path="/tmp/cursor-r22-old",
                subagent_id="child", kanban_work_handle=old["handle"],
            ))

    def test_delayed_prompt_does_not_repair_unregistered_start(self):
        old = self.start(
            generation="g", transcript_path="/tmp/cursor-r22-old-start"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r22-old-start",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r22-old-start",
        ))
        dummy = self.store.start_execution(
            "codex", "dummy-r22", None, "run-dummy",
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
                 f"r22-{index}", stamp, stamp),
            )
        db.commit()
        db.close()
        with self.assertRaisesRegex(BridgeError, "queue is full"):
            self.start(
                generation="g2", transcript_path="/tmp/cursor-r22-new-start"
            )
        current = self.store.current_execution("cursor", "conv-a", None)
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        with self.assertRaisesRegex(BridgeError, "ended generation"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="g", prompt="late",
                attachments=[], transcript_path="/tmp/cursor-r22-old-start",
            ))
        retry = self.start(
            generation="g2", transcript_path="/tmp/cursor-r22-new-start"
        )
        self.assertEqual(retry.lifecycle["handle"], current.handle)
        self.assertNotEqual(old["handle"], current.handle)

    def test_succession_survives_expired_normal_starts(self):
        def cycle():
            started = self.start(
                generation="g", transcript_path="/tmp/cursor-r22-cycle"
            ).lifecycle
            self.adapter.adapt("sessionEnd", self.payload(
                "sessionEnd", generation="g", session_id="conv-a",
                reason="completed", duration_ms=1, is_background_agent=False,
                final_status="completed",
                transcript_path="/tmp/cursor-r22-cycle",
            ))
            resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="p2", prompt="resume",
                attachments=[], transcript_path="/tmp/cursor-r22-cycle",
                kanban_work_handle=started["handle"],
            )).lifecycle
            self.adapter.adapt("sessionEnd", self.payload(
                "sessionEnd", generation="p2", session_id="conv-a",
                reason="completed", duration_ms=2, is_background_agent=False,
                final_status="completed",
                transcript_path="/tmp/cursor-r22-cycle",
                kanban_work_handle=resumed["handle"],
            ))
            return started, resumed
        first_start, first_resume = cycle()
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        self.clock.advance(days=8)
        self.store.cleanup(self.clock())
        second_start, second_resume = cycle()
        self.assertNotEqual(second_start["handle"], first_start["handle"])
        self.assertNotEqual(second_resume["handle"], first_resume["handle"])

    def test_reused_call_id_refreshes_generation_marker(self):
        live = self.start(
            generation="g1", transcript_path="/tmp/cursor-r22-marker"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r22-marker",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g1", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r22-marker",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g1", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r22-marker",
        ))
        self.clock.advance(days=8)
        self.store.cleanup(self.clock())
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r22-marker",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g2", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r22-marker",
        ))
        finished = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g2", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r22-marker",
        ))
        self.assertEqual(finished.lifecycle["handle"], live["handle"])
        self.assertFalse(self.store.tool_operation(live["handle"], "t")["active"])

    def test_replayed_stop_stays_deduped_after_cleanup(self):
        live = self.start(
            generation="g1", transcript_path="/tmp/cursor-r22-stop"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r22-stop",
        ))
        first = self.adapter.adapt("stop", self.payload(
            "stop", generation="g1", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-r22-stop",
        ))
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r22-stop",
        ))
        self.clock.advance(days=8)
        self.store.cleanup(self.clock())
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g3", prompt="c",
            attachments=[], transcript_path="/tmp/cursor-r22-stop",
        ))
        replay = self.adapter.adapt("stop", self.payload(
            "stop", generation="g1", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-r22-stop",
        ))
        self.assertEqual(replay.lifecycle["handle"], live["handle"])
        self.assertFalse(self.store.unsettled_stops(live["handle"]))
        self.assertEqual(
            replay.lifecycle.get("operation_id"),
            first.lifecycle.get("operation_id"),
        )

    def test_child_start_replay_keeps_live_replacement(self):
        parent = self.start(
            generation="g1", transcript_path="/tmp/cursor-r22-child"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r22-child",
        ))
        self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g1", subagent_id="z",
            subagent_type="generalPurpose", task="x",
            parent_conversation_id="conv-a", tool_call_id="c1",
            subagent_model="m", is_parallel_worker=False,
            transcript_path="/tmp/cursor-r22-child",
            kanban_work_handle=parent["handle"],
        ))
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r22-child",
        ))
        child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g2", subagent_id="z",
            subagent_type="generalPurpose", task="y",
            parent_conversation_id="conv-a", tool_call_id="c2",
            subagent_model="m", is_parallel_worker=False,
            transcript_path="/tmp/cursor-r22-child",
            kanban_work_handle=parent["handle"],
        )).lifecycle
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        self.clock.advance(days=8)
        self.store.cleanup(self.clock())
        with self.assertRaisesRegex(BridgeError, "ended"):
            self.adapter.adapt("subagentStart", self.payload(
                "subagentStart", generation="g1", subagent_id="z",
                subagent_type="generalPurpose", task="x",
                parent_conversation_id="conv-a", tool_call_id="c1",
                subagent_model="m", is_parallel_worker=False,
                transcript_path="/tmp/cursor-r22-child",
                kanban_work_handle=parent["handle"],
            ))
        self.assertEqual(self.store.get_execution(child["handle"]).state, "active")
