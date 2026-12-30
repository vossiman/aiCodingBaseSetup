import os
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from lib.kanban_work.adapters import CursorAdapter
from lib.kanban_work.events import EventIngestor
from lib.kanban_work.queue import LifecycleQueue
from lib.kanban_work.schema import BridgeError
from lib.kanban_work.store import Store
from tests.python.test_kanban_work_adapters import Clock


class CursorRoundTwentyOneTests(unittest.TestCase):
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

    def test_expired_mismatched_completion_keeps_resumed_call(self):
        old = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r21-cli"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r21-cli",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r21-cli",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r21-cli",
        ))
        self.clock.advance(days=7, seconds=-30)
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r21-cli",
        ))
        self.clock.advance(seconds=60)
        self.store.cleanup(self.clock())
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r21-cli",
            kanban_work_handle=old["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p2", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r21-cli",
            kanban_work_handle=resumed["handle"],
        ))
        replay = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r21-cli",
        ))
        self.assertEqual(replay.lifecycle["handle"], old["handle"])
        self.assertTrue(self.store.tool_operation(resumed["handle"], "t")["active"])

    def test_ambiguous_old_transcript_does_not_close_replacement(self):
        first = self.start(
            generation="g", transcript_path="/tmp/cursor-r21-x"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r21-x",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r21-x",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r21-x",
        ))
        self.clock.advance(days=7, seconds=-30)
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-r21-x",
        ))
        second = self.start(
            generation="g", transcript_path="/tmp/cursor-r21-x"
        ).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-r21-x",
        ))
        self.clock.advance(seconds=60)
        self.store.cleanup(self.clock())
        live = self.start(
            generation="g", transcript_path="/tmp/cursor-r21-y"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="c",
            attachments=[], transcript_path="/tmp/cursor-r21-y",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r21-y",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r21-x",
        ))
        self.assertTrue(self.store.tool_operation(live["handle"], "t")["active"])
        self.assertNotEqual(first["handle"], live["handle"])
        self.assertNotEqual(second["handle"], live["handle"])

    def test_missing_root_receipt_still_finds_chained_start(self):
        first = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r21-shared",
        )).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r21-shared",
            kanban_work_handle=first["handle"],
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r21-shared",
            kanban_work_handle=first["handle"],
        )).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="p2", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r21-shared",
            kanban_work_handle=resumed["handle"],
        ))
        start_id = self.adapter._start_event_id(
            "conv-a", "/tmp/cursor-r21-shared", resumed["handle"]
        )
        minted = self.ingress.ingest_event("cursor", "start", {
            "native_event_id": start_id, "native_session_id": "conv-a",
            "subagent_id": None, "checkout": str(self.checkout),
            "lifecycle_capable": True,
        })
        prompt = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p3", prompt="fresh",
            attachments=[], transcript_path="/tmp/cursor-r21-shared",
        ))
        self.assertEqual(prompt.lifecycle["handle"], minted["handle"])

    def test_expired_prompt_resume_mints_a_fresh_identity(self):
        first = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r21-id",
        )).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r21-id",
            kanban_work_handle=first["handle"],
        ))
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        self.clock.advance(days=8)
        self.store.cleanup(self.clock())
        second = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r21-id",
        )).lifecycle
        self.assertNotEqual(second["handle"], first["handle"])
        self.assertNotEqual(second["run_generation"], first["run_generation"])

    def test_legacy_delayed_prompt_does_not_repair_live_start(self):
        old = self.start(generation="g1").lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="a", attachments=[],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g1", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
        ))
        live = self.start(generation="g2").lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g2", prompt="b", attachments=[],
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="g2", status="completed", loop_count=0,
        ))
        execution = self.store.get_execution(live["handle"])
        db = sqlite3.connect(self.store.path)
        for marker in (
            self.adapter._session_start_marker(execution),
            self.adapter._resume_marker(execution),
        ):
            db.execute(
                "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
                ("cursor", marker),
            )
        db.commit()
        db.close()
        with self.assertRaisesRegex(BridgeError, "ended generation"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="g1", prompt="late",
                attachments=[],
            ))
        self.assertTrue(self.store.unsettled_stops(live["handle"]))
        self.assertNotEqual(old["handle"], live["handle"])
