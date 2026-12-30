import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from lib.kanban_work.adapters import ClaudeCodexAdapter, CursorAdapter
from lib.kanban_work.events import EventIngestor
from lib.kanban_work.queue import LifecycleQueue
from lib.kanban_work.store import Store
from tests.python.test_kanban_work_adapters import Clock


class CursorRoundTwentyTests(unittest.TestCase):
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
        self.claude = ClaudeCodexAdapter(
            self.store, self.ingress, now=self.clock,
            version_provider=lambda harness: {
                "claude": "2.1.268", "codex": "0.154.0",
            }[harness],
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

    def test_claude_and_codex_finish_with_transcript_path(self):
        for harness in ("claude", "codex"):
            self.claude.adapt(harness, "SessionStart", {
                "session_id": f"{harness}-a", "hook_event_name": "SessionStart",
                "source": "startup", "cwd": str(self.checkout),
                "transcript_path": f"/tmp/{harness}-a.jsonl",
            })
            prompt_id = "turn_id" if harness == "codex" else "prompt_id"
            self.claude.adapt(harness, "UserPromptSubmit", {
                "session_id": f"{harness}-a",
                "hook_event_name": "UserPromptSubmit",
                prompt_id: "turn-1", "prompt": "work",
                "cwd": str(self.checkout),
                "transcript_path": f"/tmp/{harness}-a.jsonl",
            })
            started = self.claude.adapt(harness, "PreToolUse", {
                "session_id": f"{harness}-a", "hook_event_name": "PreToolUse",
                prompt_id: "turn-1", "tool_use_id": "t", "tool_name": "Read",
                "tool_input": {}, "cwd": str(self.checkout),
                "transcript_path": f"/tmp/{harness}-a.jsonl",
            })
            finished = self.claude.adapt(harness, "PostToolUse", {
                "session_id": f"{harness}-a", "hook_event_name": "PostToolUse",
                prompt_id: "turn-1", "tool_use_id": "t", "tool_name": "Read",
                "tool_input": {}, "tool_response": {},
                "cwd": str(self.checkout),
                "transcript_path": f"/tmp/{harness}-a.jsonl",
            })
            self.assertEqual(finished.lifecycle["handle"], started.lifecycle["handle"])
            self.assertFalse(
                self.store.tool_operation(started.lifecycle["handle"], "t")["active"]
            )

    def test_resumed_completion_from_another_prompt_keeps_live_call(self):
        old = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-r20-cli"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="conv-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r20-cli",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r20-cli",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r20-cli",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r20-cli",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r20-cli",
            kanban_work_handle=old["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p2", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r20-cli",
            kanban_work_handle=resumed["handle"],
        ))
        for hint in (None, resumed["handle"]):
            extra = {"kanban_work_handle": hint} if hint else {}
            replay = self.adapter.adapt("postToolUse", self.payload(
                "postToolUse", generation="conv-a", tool_use_id="t",
                tool_name="Read", tool_input={}, tool_output="{}", duration=1,
                transcript_path="/tmp/cursor-r20-cli", **extra,
            ))
            self.assertEqual(replay.lifecycle["handle"], old["handle"])
            self.assertTrue(
                self.store.tool_operation(resumed["handle"], "t")["active"]
            )
        finished = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="p2", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r20-cli",
            kanban_work_handle=resumed["handle"],
        ))
        self.assertEqual(finished.lifecycle["handle"], resumed["handle"])
        self.assertFalse(self.store.tool_operation(resumed["handle"], "t")["active"])

    def test_unique_transcript_finish_ignores_stale_handle(self):
        old = self.start(
            generation="g", transcript_path="/tmp/cursor-r20-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r20-old",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r20-old",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r20-old",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r20-old",
        ))
        live = self.start(
            generation="g", transcript_path="/tmp/cursor-r20-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r20-new",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r20-new",
            kanban_work_handle=old["handle"],
        ))
        finished = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r20-new",
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(finished.lifecycle["handle"], live["handle"])
        self.assertFalse(self.store.tool_operation(live["handle"], "t")["active"])

    def test_ended_transcript_owner_survives_expired_tool_receipts(self):
        old = self.start(
            generation="g", transcript_path="/tmp/cursor-r20-exp-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r20-exp-old",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r20-exp-old",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r20-exp-old",
        ))
        self.clock.advance(days=7, seconds=-30)
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r20-exp-old",
        ))
        self.clock.advance(seconds=60)
        self.store.cleanup(self.clock())
        live = self.start(
            generation="g", transcript_path="/tmp/cursor-r20-exp-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r20-exp-new",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r20-exp-new",
        ))
        replay = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r20-exp-old",
        ))
        self.assertEqual(replay.lifecycle["handle"], old["handle"])
        self.assertTrue(self.store.tool_operation(live["handle"], "t")["active"])

    def test_rejected_child_completion_does_not_close_replacement(self):
        parent = self.start(
            generation="g", transcript_path="/tmp/cursor-r20-child-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r20-child-old",
        ))
        self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g", subagent_id="child",
            subagent_type="generalPurpose", task="x",
            parent_conversation_id="conv-a", tool_call_id="c1",
            subagent_model="m", is_parallel_worker=False,
            transcript_path="/tmp/cursor-r20-child-old",
            kanban_work_handle=parent["handle"],
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r20-child-old", subagent_id="child",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r20-child-old", subagent_id="child",
        ))
        self.clock.advance(days=7, seconds=-30)
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r20-child-old",
        ))
        self.clock.advance(seconds=60)
        self.store.cleanup(self.clock())
        parent2 = self.start(
            generation="g", transcript_path="/tmp/cursor-r20-child-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-r20-child-new",
        ))
        child2 = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g", subagent_id="child",
            subagent_type="generalPurpose", task="y",
            parent_conversation_id="conv-a", tool_call_id="c2",
            subagent_model="m", is_parallel_worker=False,
            transcript_path="/tmp/cursor-r20-child-new",
            kanban_work_handle=parent2["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={},
            transcript_path="/tmp/cursor-r20-child-new", subagent_id="child",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="t",
            tool_name="Read", tool_input={}, tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-r20-child-old", subagent_id="child",
            kanban_work_handle=parent["handle"],
        ))
        self.assertTrue(self.store.tool_operation(child2["handle"], "t")["active"])

    def test_registered_start_after_resume_recovers(self):
        first = self.start(
            generation="g", transcript_path="/tmp/cursor-r20-shared"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-r20-shared",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r20-shared",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-r20-shared",
            kanban_work_handle=first["handle"],
        )).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="p2", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-r20-shared",
            kanban_work_handle=resumed["handle"],
        ))
        start_id = self.adapter._start_event_id(
            "conv-a", "/tmp/cursor-r20-shared", resumed["handle"]
        )
        minted = self.ingress.ingest_event("cursor", "start", {
            "native_event_id": start_id, "native_session_id": "conv-a",
            "subagent_id": None, "checkout": str(self.checkout),
            "lifecycle_capable": True,
        })
        retry = self.start(
            generation="g", transcript_path="/tmp/cursor-r20-shared"
        )
        self.assertEqual(retry.lifecycle["handle"], minted["handle"])
        prompt = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="c",
            attachments=[], transcript_path="/tmp/cursor-r20-shared",
        ))
        self.assertEqual(prompt.lifecycle["handle"], minted["handle"])
