import os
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


class CursorRoundEighteenTests(unittest.TestCase):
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

    def end(self, generation, transcript, handle=None, duration=1):
        extra = {
            "session_id": "conv-a", "reason": "completed",
            "duration_ms": duration, "is_background_agent": False,
            "final_status": "completed", "transcript_path": transcript,
        }
        if handle is not None:
            extra["kanban_work_handle"] = handle
        return self.adapter.adapt(
            "sessionEnd", self.payload("sessionEnd", generation=generation, **extra)
        )

    def test_interrupted_restart_recovers_unbound_successor(self):
        old = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r18-start"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r18-start",
        ))
        self.end("conv-a", "/tmp/cursor-r18-start")
        start_id = self.adapter._start_event_id(
            "conv-a", "/tmp/cursor-r18-start", old["handle"]
        )
        minted = self.ingress.ingest_event("cursor", "start", {
            "native_event_id": start_id, "native_session_id": "conv-a",
            "subagent_id": None, "checkout": str(self.checkout),
            "lifecycle_capable": True,
        })
        prompt = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r18-start",
        ))
        self.assertEqual(prompt.lifecycle["handle"], minted["handle"])
        retry = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r18-start"
        )
        self.assertEqual(retry.lifecycle["handle"], minted["handle"])
        tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="r18-start",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-r18-start",
        ))
        self.assertEqual(tool.lifecycle["handle"], minted["handle"])

    def test_stale_handle_finish_closes_proven_live_tool(self):
        first = self.start(
            generation="g1", transcript_path="/tmp/cursor-r18-a"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r18-a",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g1", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-r18-a",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g1", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1, transcript_path="/tmp/cursor-r18-a",
        ))
        self.end("g1", "/tmp/cursor-r18-a")
        second = self.start(
            generation="g2", transcript_path="/tmp/cursor-r18-b"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r18-b",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g2", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-r18-b",
            kanban_work_handle=first["handle"],
        ))
        finished = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g2", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1, transcript_path="/tmp/cursor-r18-b",
            kanban_work_handle=first["handle"],
        ))
        self.assertEqual(finished.lifecycle["handle"], second["handle"])
        self.assertFalse(self.store.tool_operation(second["handle"], "t")["active"])

    def test_delayed_old_transcript_prompt_does_not_settle_resume(self):
        ended = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r18-x"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r18-x",
        ))
        self.end("conv-a", "/tmp/cursor-r18-x")
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r18-y",
            kanban_work_handle=ended["handle"],
        )).lifecycle
        self.adapter.adapt("stop", self.payload(
            "stop", generation="p2", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-r18-y",
            kanban_work_handle=resumed["handle"],
        ))
        with self.assertRaisesRegex(BridgeError, "ended generation"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="unseen", prompt="late",
                attachments=[], transcript_path="/tmp/cursor-r18-x",
                kanban_work_handle=ended["handle"],
            ))
        self.assertTrue(self.store.unsettled_stops(resumed["handle"]))

    def test_recently_ended_ownership_survives_cleanup(self):
        aged = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r18-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r18-old",
        ))
        self.clock.advance(days=7, seconds=-30)
        self.end("conv-a", "/tmp/cursor-r18-old", aged["handle"])
        replacement = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r18-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r18-new",
            kanban_work_handle=replacement["handle"],
        ))
        self.clock.advance(seconds=60)
        self.store.cleanup(self.clock())
        delayed = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-r18-old",
            kanban_work_handle=aged["handle"],
        ))
        self.assertEqual(delayed.lifecycle["handle"], aged["handle"])
        self.assertFalse(self.store.unsettled_stops(replacement["handle"]))
        stale_tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="old-tool",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-r18-old",
            kanban_work_handle=aged["handle"],
        ))
        self.assertNotEqual(
            stale_tool.lifecycle.get("handle"), replacement["handle"]
        )

    def test_latest_start_owner_and_live_receipts_follow_retention(self):
        prior = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r18-latest"
        ).lifecycle
        self.end("conv-a", "/tmp/cursor-r18-latest")
        live = self.start(
            generation="g-live", transcript_path="/tmp/cursor-r18-latest"
        ).lifecycle
        row = self.store._connection.execute(
            "SELECT handle FROM native_events WHERE native_event_id=?",
            (self.adapter._latest_start_event_id(
                "conv-a", "/tmp/cursor-r18-latest"
            ),),
        ).fetchone()
        self.assertEqual(row[0], live["handle"])
        self.assertNotEqual(prior["handle"], live["handle"])
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g-live", tool_use_id="keep",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-r18-latest",
        ))
        # A missing sessionEnd must not pin a generation marker per call forever.
        marker = self.adapter._tool_generation_event_id(
            "conv-a", None, "keep", live["run_generation"]
        )
        self.clock.advance(days=8)
        self.store.cleanup(self.clock())
        self.assertIsNotNone(self.store.native_event("cursor", marker))
        retry = self.start(
            generation="g-live", transcript_path="/tmp/cursor-r18-latest"
        )
        self.assertEqual(retry.lifecycle["handle"], live["handle"])
        tools = self.store._connection.execute(
            "SELECT count(*) FROM native_events "
            "WHERE handle=? AND event_name='tool_start'",
            (live["handle"],),
        ).fetchone()[0]
        self.assertEqual(tools, 0)
        activity = self.store._connection.execute(
            "SELECT count(*) FROM native_events "
            "WHERE handle=? AND event_name='activity'",
            (live["handle"],),
        ).fetchone()[0]
        self.assertGreater(activity, 0)
        self.clock.advance(days=7)
        self.store.cleanup(self.clock())
        self.assertIsNone(self.store.native_event("cursor", marker))

    def test_child_finish_accepts_verified_parent_handle(self):
        parent = self.start(
            generation="g", transcript_path="/tmp/cursor-r18-child"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r18-child",
        ))
        self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g", subagent_id="child",
            subagent_type="generalPurpose", task="x",
            parent_conversation_id="conv-a", tool_call_id="c1",
            subagent_model="m", is_parallel_worker=False,
            transcript_path="/tmp/cursor-r18-child",
            kanban_work_handle=parent["handle"],
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r18-child", subagent_id="child",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r18-child", subagent_id="child",
        ))
        self.end("g", "/tmp/cursor-r18-child")
        parent2 = self.start(
            generation="g2", transcript_path="/tmp/cursor-r18-child2"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r18-child2",
        ))
        child2 = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g2", subagent_id="child",
            subagent_type="generalPurpose", task="y",
            parent_conversation_id="conv-a", tool_call_id="c2",
            subagent_model="m", is_parallel_worker=False,
            transcript_path="/tmp/cursor-r18-child2",
            kanban_work_handle=parent2["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g2", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r18-child2", subagent_id="child",
            kanban_work_handle=parent2["handle"],
        ))
        finished = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g2", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r18-child2", subagent_id="child",
            kanban_work_handle=parent2["handle"],
        ))
        self.assertEqual(finished.lifecycle["handle"], child2["handle"])
        self.assertFalse(
            self.store.tool_operation(child2["handle"], "t")["active"]
        )
