import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from lib.kanban_work.adapters import CursorAdapter, _event_id
from lib.kanban_work.events import EventIngestor
from lib.kanban_work.queue import LifecycleQueue
from lib.kanban_work.store import Store
from tests.python.test_kanban_work_adapters import Clock


class CursorRoundNineteenTests(unittest.TestCase):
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

    def test_replayed_cli_completion_does_not_close_resumed_call(self):
        old = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r19-cli"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r19-cli",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r19-cli",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r19-cli",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r19-cli",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r19-cli",
            kanban_work_handle=old["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p2", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r19-cli",
            kanban_work_handle=resumed["handle"],
        ))
        replay = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r19-cli",
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(replay.lifecycle["handle"], old["handle"])
        self.assertTrue(self.store.tool_operation(resumed["handle"], "t")["active"])
        finished = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="p2", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r19-cli",
            kanban_work_handle=resumed["handle"],
        ))
        self.assertEqual(finished.lifecycle["handle"], resumed["handle"])
        self.assertFalse(self.store.tool_operation(resumed["handle"], "t")["active"])

    def test_expired_completion_does_not_close_resumed_reuse(self):
        old = self.start(
            generation="g1", transcript_path="/tmp/cursor-r19-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r19-old",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g1", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r19-old",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g1", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r19-old",
        ))
        self.clock.advance(days=7, seconds=-30)
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g1", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r19-old",
            kanban_work_handle=old["handle"],
        ))
        self.clock.advance(seconds=60)
        self.store.cleanup(self.clock())
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r19-new",
            kanban_work_handle=old["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p2", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r19-new",
            kanban_work_handle=resumed["handle"],
        ))
        replay = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g1", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r19-old",
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(replay.lifecycle["handle"], old["handle"])
        self.assertTrue(self.store.tool_operation(resumed["handle"], "t")["active"])

    def test_unique_generation_finish_ignores_stale_handle_without_transcript(self):
        old = self.start(generation="g1").lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="a", attachments=[],
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g1", tool_use_id="t",
            tool_name="Read", tool_input={},
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g1", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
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
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g2", tool_use_id="t",
            tool_name="Read", tool_input={},
            kanban_work_handle=old["handle"],
        ))
        finished = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g2", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(finished.lifecycle["handle"], live["handle"])
        self.assertFalse(self.store.tool_operation(live["handle"], "t")["active"])

    def test_interrupted_resume_recovers_after_registration(self):
        old = self.start(
            generation="g", transcript_path="/tmp/cursor-r19-resume"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r19-resume",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r19-resume",
        ))
        start_id = _event_id(
            "prompt-revive", "cursor", "conv-a", "p2", old["handle"]
        )
        minted = self.ingress.ingest_event("cursor", "resume", {
            "native_event_id": start_id, "native_session_id": "conv-a",
            "subagent_id": None, "checkout": str(self.checkout),
            "lifecycle_capable": True,
        })
        retry = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r19-resume",
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(retry.lifecycle["handle"], minted["handle"])
        tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p2", tool_use_id="late",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r19-resume",
        ))
        self.assertEqual(tool.lifecycle["handle"], minted["handle"])

    def test_transcriptless_start_retry_restores_missing_marker(self):
        old = self.start(generation="g").lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r19-shared",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r19-shared",
        ))
        start_id = self.adapter._start_event_id("conv-a", None, old["handle"])
        minted = self.ingress.ingest_event("cursor", "start", {
            "native_event_id": start_id, "native_session_id": "conv-a",
            "subagent_id": None, "checkout": str(self.checkout),
            "lifecycle_capable": True,
        })
        retry = self.start(generation="g")
        self.assertEqual(retry.lifecycle["handle"], minted["handle"])
        self.assertIsNotNone(self.store.native_event(
            "cursor", self.adapter._missing_transcript_event_id(minted["handle"])
        ))
        prompt = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r19-shared",
        ))
        self.assertEqual(prompt.lifecycle["handle"], minted["handle"])

    def test_transcriptless_resume_learns_from_terminal_hooks(self):
        old = self.start(
            generation="g", transcript_path="/tmp/cursor-r19-term"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r19-term",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r19-term",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], kanban_work_handle=old["handle"],
        )).lifecycle
        stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-r19-term",
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(stop.lifecycle["handle"], resumed["handle"])
        ended = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r19-term",
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(ended.lifecycle["handle"], resumed["handle"])
        self.assertEqual(self.store.get_execution(resumed["handle"]).state, "ended")
