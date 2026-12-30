import json
import os
import re
import sqlite3
import tempfile
import threading
import time
import unittest
from datetime import UTC, datetime, timedelta
from pathlib import Path
from unittest import mock

from lib.kanban_work.adapters import (
    UNSETTLED_STOP,
    AntigravityAdapter,
    ClaudeCodexAdapter,
    CursorAdapter,
    OpenCodeAdapter,
    _client_version,
    _hook_instructions,
)
from lib.kanban_work.events import EventIngestor
from lib.kanban_work.queue import LifecycleQueue
from lib.kanban_work.schema import BridgeError
from lib.kanban_work.store import MAX_QUEUE_ROWS, Store
from lib.kanban_work.transcript import ResultWatch


NOW = datetime(2026, 9, 12, 12, tzinfo=UTC)


class Clock:
    def __init__(self):
        self.value = NOW

    def __call__(self):
        return self.value

    def advance(self, **parts):
        self.value += timedelta(**parts)


class AdapterTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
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
        self.versions = {"claude": "2.1.268", "codex": "0.154.0"}
        self.adapter = ClaudeCodexAdapter(
            self.store,
            self.ingress,
            now=self.clock,
            version_provider=lambda harness: self.versions[harness],
            instructions_provider=lambda harness: "Kanban workflow",
        )

    def tearDown(self):
        self.store.close()
        self.env.stop()
        self.temp.cleanup()

    @staticmethod
    def start_payload(session="native-a", source="startup", **extra):
        return {
            "session_id": session,
            "hook_event_name": "SessionStart",
            "source": source,
            "cwd": "/tmp/repo",
            "transcript_path": f"/tmp/{session}.jsonl",
            **extra,
        }

    @staticmethod
    def prompt_payload(harness="claude", session="native-a", turn="turn-1", agent=None):
        payload = {
            "session_id": session,
            "hook_event_name": "UserPromptSubmit",
            "prompt": "work",
            "cwd": "/tmp/repo",
        }
        payload["turn_id" if harness == "codex" else "prompt_id"] = turn
        if agent:
            payload["agent_id"] = agent
        return payload

    @staticmethod
    def tool_payload(tool, args, *, harness="claude", session="native-a", turn="turn-1",
                     call="call-7", agent=None, event="PreToolUse"):
        payload = {
            "session_id": session,
            "hook_event_name": event,
            "tool_use_id": call,
            "tool_name": tool,
            "tool_input": args,
            "cwd": "/tmp/repo",
        }
        payload["turn_id" if harness == "codex" else "prompt_id"] = turn
        if agent:
            payload["agent_id"] = agent
        if event == "PostToolUse":
            payload["tool_response"] = {}
        if event == "PostToolUseFailure":
            payload.update(error="failed", is_interrupt=False, duration_ms=12)
        return payload

    @staticmethod
    def subagent_payload(harness, event, *, session="native-a", turn="turn-1",
                         agent="agent-1"):
        payload = {
            "session_id": session,
            "hook_event_name": event,
            "agent_id": agent,
            "agent_type": "Task",
            "cwd": "/tmp/repo",
        }
        payload["turn_id" if harness == "codex" else "prompt_id"] = turn
        if event == "SubagentStop":
            payload["stop_hook_active"] = False
        return payload

    def start(self, harness="claude", session="native-a", source="startup", **extra):
        result = self.adapter.adapt(
            harness, "SessionStart", self.start_payload(session, source, **extra)
        )
        self.assertEqual(
            result.output["hookSpecificOutput"]["hookEventName"], "SessionStart"
        )
        self.assertIn("Kanban workflow", result.output["hookSpecificOutput"]["additionalContext"])
        return result.lifecycle

    def prompt(self, harness="claude", session="native-a", turn="turn-1", agent=None):
        return self.adapter.adapt(
            harness, "UserPromptSubmit",
            self.prompt_payload(harness, session, turn, agent),
        )

    def pre(self, harness, tool, args, **parts):
        return self.adapter.adapt(
            harness, "PreToolUse",
            self.tool_payload(tool, args, harness=harness, **parts),
        )

    def test_claude_start_sources_mint_fresh_generations_but_compact_preserves_current(self):
        first = self.start("claude", source="startup")
        compact = self.start("claude", source="compact")
        self.assertEqual((compact["handle"], compact["run_generation"]),
                         (first["handle"], first["run_generation"]))

        generations = {first["run_generation"]}
        for source in ("resume", "clear"):
            current = self.start("claude", source=source)
            self.assertNotIn(current["run_generation"], generations)
            generations.add(current["run_generation"])

        forked = self.start("claude", session="native-fork", source="fork")
        self.assertNotIn(forked["run_generation"], generations)

    def test_codex_ordinary_calls_emit_no_permission_decision_and_track_activity(self):
        started = self.start("codex")
        self.prompt("codex")
        cases = [
            ("web.run", {"search_query": [{"q": "Codex hooks"}]}),
            ("Bash", {"command": "git status --short"}),
            ("mcp__kanban__list_tickets", {}),
        ]
        for index, (tool, args) in enumerate(cases):
            with self.subTest(tool=tool):
                result = self.pre("codex", tool, args, call=f"ordinary-{index}")
                self.assertEqual(result.output, {})
                self.assertTrue(
                    self.store.tool_operation(started["handle"], f"ordinary-{index}")["active"]
                )

    def test_codex_supports_only_its_pinned_event_set(self):
        self.start("codex")
        with self.assertRaisesRegex(BridgeError, "unsupported codex hook event"):
            self.adapter.adapt(
                "codex", "PostToolUseFailure",
                self.tool_payload("Bash", {"command": "false"}, harness="codex",
                                  event="PostToolUseFailure"),
            )

    def test_version_probe_is_bounded_closed_stdin_and_credential_free(self):
        completed = mock.Mock(returncode=0, stdout="codex-cli 0.154.0\n")
        with mock.patch("lib.kanban_work.adapters.subprocess.run", return_value=completed) as run:
            self.assertEqual(_client_version("codex"), "0.154.0")
        args, kwargs = run.call_args
        self.assertEqual(args[0], ["codex", "--version"])
        self.assertIs(kwargs["stdin"], __import__("subprocess").DEVNULL)
        self.assertEqual(kwargs["timeout"], 2)
        self.assertFalse(kwargs["shell"])
        self.assertNotIn("KANBAN_TEST_TOKEN", kwargs["env"])
        self.assertNotIn("KANBAN_TOKEN", kwargs["env"])

    def test_start_context_is_handle_only_when_provider_has_no_instructions(self):
        adapter = ClaudeCodexAdapter(
            self.store, self.ingress, now=self.clock,
            version_provider=lambda harness: self.versions[harness],
            instructions_provider=lambda harness: None,
        )
        result = adapter.adapt("claude", "SessionStart", self.start_payload())
        self.assertEqual(
            result.output["hookSpecificOutput"]["additionalContext"],
            f"Kanban work handle: {result.lifecycle['handle']}",
        )

    def test_start_context_appends_handle_after_provider_instructions(self):
        seen = []

        def provider(harness):
            seen.append(harness)
            return "Kanban workflow\n"

        adapter = ClaudeCodexAdapter(
            self.store, self.ingress, now=self.clock,
            version_provider=lambda harness: self.versions[harness],
            instructions_provider=provider,
        )
        result = adapter.adapt("codex", "SessionStart", self.start_payload())
        self.assertEqual(
            result.output["hookSpecificOutput"]["additionalContext"],
            f"Kanban workflow\n\nKanban work handle: {result.lifecycle['handle']}",
        )
        self.assertEqual(seen, ["codex"])

    def test_default_instructions_provider_returns_nothing_for_claude(self):
        with mock.patch("lib.kanban_work.adapters.fetch_instructions") as fetch:
            self.assertIsNone(_hook_instructions("claude"))
        fetch.assert_not_called()

    def test_claim_is_denied_while_an_earlier_stop_cannot_be_settled(self):
        for harness in ("claude", "codex"):
            with self.subTest(harness=harness):
                started = self.start(harness)
                self.prompt(harness)
                with mock.patch.object(
                    self.ingress, "settle_turn", return_value=False
                ) as settle:
                    denied = self.pre(
                        harness, "mcp__kanban__claim_ticket", {"ticket": "KANBAN-2"},
                        call="claim-denied",
                    )
                output = denied.output["hookSpecificOutput"]
                self.assertEqual(output["permissionDecision"], "deny")
                self.assertEqual(output["permissionDecisionReason"], UNSETTLED_STOP)
                settle.assert_called_once_with(started["handle"])
                self.assertIsNone(self.store.tool_operation(started["handle"], "claim-denied"))

                with mock.patch.object(
                    self.ingress, "settle_turn", return_value=True
                ) as settle:
                    allowed = self.pre(
                        harness, "mcp__kanban__claim_ticket", {"ticket": "KANBAN-2"},
                        call="claim-allowed",
                    )
                if harness == "codex":
                    self.assertEqual(allowed.output, {})
                else:
                    output = allowed.output["hookSpecificOutput"]
                    self.assertEqual(output["permissionDecision"], "allow")
                    self.assertNotIn("updatedInput", output)
                settle.assert_called_once_with(started["handle"])
                self.assertTrue(
                    self.store.tool_operation(started["handle"], "claim-allowed")["active"]
                )

    def test_other_kanban_tools_are_allowed_without_inspecting_arguments(self):
        started = self.start("codex")
        self.prompt("codex")
        cases = [
            ("mcp__kanban__complete_ticket", {"handle": "not-a-uuid", "evidence": ""}),
            ("mcp__kanban__release_ticket", "not-an-object"),
            ("mcp__kanban__bind_work_session", {"unexpected": ["field"]}),
            ("mcp__kanban__list_tickets", {}),
        ]
        with mock.patch.object(self.ingress, "settle_turn", return_value=False) as settle:
            for index, (tool, args) in enumerate(cases):
                with self.subTest(tool=tool):
                    result = self.pre("codex", tool, args, call=f"other-{index}")
                    self.assertEqual(result.output, {})
                    self.assertTrue(
                        self.store.tool_operation(started["handle"], f"other-{index}")["active"]
                    )
        settle.assert_not_called()

    def test_uncorrelatable_tool_calls_are_allowed(self):
        self.start("codex")
        self.prompt("codex")
        base = self.tool_payload(
            "mcp__kanban__claim_ticket", {"ticket": "KANBAN-2"}, harness="codex",
        )
        cases = [
            {key: value for key, value in base.items() if key != "session_id"},
            {key: value for key, value in base.items() if key != "tool_use_id"},
            {**base, "turn_id": "never-submitted"},
        ]
        with mock.patch.object(self.ingress, "settle_turn", return_value=False) as settle:
            for payload in cases:
                result = self.adapter.adapt("codex", "PreToolUse", payload)
                self.assertEqual(result.output, {})
                self.assertIsNone(result.lifecycle)
        settle.assert_not_called()
        shell = self.tool_payload("Bash", {"command": ["not", "text"]}, harness="codex")
        result = self.adapter.adapt("codex", "PreToolUse", shell)
        self.assertEqual(result.output, {})

    def test_user_prompt_submit_settles_the_previous_turn_for_its_execution(self):
        for harness in ("claude", "codex"):
            with self.subTest(harness=harness):
                started = self.start(harness)
                self.prompt(harness, turn="turn-1")
                self.adapter.adapt(harness, "Stop", {
                    **self.prompt_payload(harness, turn="turn-1"),
                    "hook_event_name": "Stop",
                })
                self.assertEqual(len(self.store.unsettled_stops(started["handle"])), 1)
                with mock.patch.object(
                    self.ingress, "settle_turn", wraps=self.ingress.settle_turn
                ) as settle:
                    self.prompt(harness, turn="turn-2")
                settle.assert_called_once_with(started["handle"])
                self.assertEqual(self.store.unsettled_stops(started["handle"]), [])

    def test_prompt_after_an_ended_generation_mints_a_fresh_one_and_hands_over(self):
        # An idle reap closes the process (SessionEnd) and the harness resumes
        # the same native session later without a SessionStart that reaches us.
        old = self.start("claude")
        self.prompt("claude", turn="turn-1")
        self.adapter.adapt("claude", "SessionEnd", {
            "session_id": "native-a", "hook_event_name": "SessionEnd",
            "reason": "other", "cwd": "/tmp/repo",
            "transcript_path": "/tmp/native-a.jsonl",
        })
        self.assertEqual(self.store.get_execution(old["handle"]).state, "ended")

        self.clock.advance(minutes=30)
        result = self.prompt("claude", turn="turn-2")

        new = result.lifecycle
        self.assertEqual(new["status"], "observed")
        self.assertNotEqual(new["handle"], old["handle"])
        output = result.output["hookSpecificOutput"]
        self.assertEqual(output["hookEventName"], "UserPromptSubmit")
        self.assertIn(f"Kanban work handle: {new['handle']}", output["additionalContext"])
        self.assertNotIn(old["handle"], output["additionalContext"])
        self.assertEqual(self.store.get_execution(new["handle"]).state, "active")
        self.assertEqual([row.kind for row in self.queue.pending(new["handle"])],
                         ["register", "activity"])
        claim = self.pre("claude", "mcp__kanban__claim_ticket",
                         {"handle": new["handle"]}, turn="turn-2")
        self.assertEqual(claim.lifecycle["handle"], new["handle"])
        self.assertEqual(self.prompt("claude", turn="turn-2").lifecycle["handle"],
                         new["handle"])

    def test_replayed_old_prompt_after_session_end_does_not_consume_the_revival(self):
        old = self.start("claude")
        self.prompt("claude", turn="turn-1")
        self.adapter.adapt("claude", "SessionEnd", {
            "session_id": "native-a", "hook_event_name": "SessionEnd",
            "reason": "other", "cwd": "/tmp/repo",
            "transcript_path": "/tmp/native-a.jsonl",
        })
        with self.assertRaises(BridgeError):
            self.prompt("claude", turn="turn-1")
        self.assertEqual(
            [e.state for e in self.store.executions_for_native("claude", "native-a", None)],
            ["ended"],
        )
        result = self.prompt("claude", turn="turn-2")
        self.assertNotEqual(result.lifecycle["handle"], old["handle"])
        self.assertIn(result.lifecycle["handle"],
                      result.output["hookSpecificOutput"]["additionalContext"])

    def test_prompt_without_any_generation_still_fails_closed(self):
        with self.assertRaisesRegex(BridgeError, "no current Kanban work handle"):
            self.prompt("claude", session="never-started")

    def test_codex_prompt_after_an_ended_generation_still_fails_closed(self):
        self.start("codex")
        self.prompt("codex", turn="turn-1")
        self.adapter.adapt("codex", "SessionEnd", {
            "session_id": "native-a", "hook_event_name": "SessionEnd",
            "reason": "other", "cwd": "/tmp/repo",
            "transcript_path": "/tmp/native-a.jsonl",
        })
        with self.assertRaisesRegex(BridgeError, "no current Kanban work handle"):
            self.prompt("codex", turn="turn-2")

    def test_read_and_unrelated_tools_allow_without_prompt_correlation(self):
        self.start("codex")
        read = self.pre("codex", "mcp__kanban__list_tickets", {})
        unrelated = self.pre("codex", "Bash", {"command": "git status --short"})
        self.assertEqual(read.output, {})
        self.assertEqual(unrelated.output, {})

    def test_delayed_post_after_resume_closes_only_captured_old_generation(self):
        old = self.start("codex")
        self.prompt("codex", turn="turn-old")
        self.pre("codex", "Bash", {"command": "sleep 1"}, turn="turn-old", call="long-1")
        self.assertTrue(self.store.tool_operation(old["handle"], "long-1")["active"])

        current = self.start("codex", source="resume")
        post = self.tool_payload(
            "Bash", {"command": "sleep 1"}, turn="turn-old", call="long-1",
            event="PostToolUse", harness="codex",
        )
        result = self.adapter.adapt("codex", "PostToolUse", post)
        self.assertEqual(result.lifecycle["handle"], old["handle"])
        self.assertNotEqual(result.lifecycle["handle"], current["handle"])
        self.assertIsNone(self.store.tool_operation(current["handle"], "long-1"))

    def test_long_codex_tool_stays_open_until_original_post_then_stop_releases(self):
        started = self.start("codex")
        self.prompt("codex")
        self.pre("codex", "Bash", {"command": "long command"}, call="unified-1")
        stop = {**self.prompt_payload("codex"), "hook_event_name": "Stop",
                "stop_hook_active": False, "last_assistant_message": "waiting"}
        held = self.adapter.adapt("codex", "Stop", stop)
        self.assertEqual(held.lifecycle["status"], "deferred_active_work")
        self.assertTrue(self.store.tool_operation(started["handle"], "unified-1")["active"])

        self.adapter.adapt("codex", "PostToolUse", self.tool_payload(
            "Bash", {"command": "long command"}, harness="codex",
            call="unified-1", event="PostToolUse"
        ))
        self.assertFalse(self.store.tool_operation(started["handle"], "unified-1")["active"])
        released = self.adapter.adapt("codex", "Stop", {**stop, "last_assistant_message": "done"})
        self.assertEqual(released.lifecycle["status"], "observed")

    def test_claude_background_tasks_and_crons_suppress_parent_stop(self):
        started = self.start("claude")
        self.prompt()
        for index, extra in enumerate((
            {"background_tasks": [{"id": "bg-1"}]},
            {"session_crons": [{"id": "cron-1"}]},
        )):
            stop = {**self.prompt_payload(turn=f"turn-{index + 1}"),
                    "hook_event_name": "Stop", **extra}
            self.prompt(turn=f"turn-{index + 1}")
            result = self.adapter.adapt("claude", "Stop", stop)
            self.assertEqual(result.lifecycle["status"], "deferred_active_work")
        self.assertNotIn("stop", [row.kind for row in self.queue.pending(started["handle"])])
        self.assertEqual(self.store.unsettled_stops(started["handle"]), [])

    def test_child_stop_ends_child_without_releasing_parent(self):
        parent = self.start("claude")
        self.prompt(turn="child-turn")
        child_result = self.adapter.adapt(
            "claude", "SubagentStart",
            self.subagent_payload("claude", "SubagentStart", turn="child-turn"),
        )
        self.assertIn("Kanban workflow", child_result.output[
            "hookSpecificOutput"]["additionalContext"])
        child_start = child_result.lifecycle
        child = child_start["handle"]
        self.assertEqual(
            child_result.output["hookSpecificOutput"]["additionalContext"],
            f"Kanban workflow\n\nKanban work handle: {child}",
        )
        self.assertNotEqual(child, parent["handle"])

        result = self.adapter.adapt(
            "claude", "SubagentStop",
            self.subagent_payload("claude", "SubagentStop", turn="child-turn"),
        )
        self.assertEqual(result.lifecycle["handle"], child)
        self.assertEqual(self.store.get_execution(child).state, "ended")
        self.assertNotEqual(self.store.get_execution(parent["handle"]).state, "ended")

    def test_same_child_id_after_parent_resume_gets_a_fresh_child_generation(self):
        self.start("claude")
        self.prompt(turn="old-turn")
        first = self.adapter.adapt(
            "claude", "SubagentStart",
            self.subagent_payload("claude", "SubagentStart", turn="old-turn"),
        ).lifecycle
        self.start("claude", source="resume")
        self.prompt(turn="new-turn")
        second = self.adapter.adapt(
            "claude", "SubagentStart",
            self.subagent_payload("claude", "SubagentStart", turn="new-turn"),
        ).lifecycle
        self.assertNotEqual(first["handle"], second["handle"])
        self.assertNotEqual(first["run_generation"], second["run_generation"])

    def test_parent_stop_waits_for_live_child(self):
        self.start("claude")
        self.prompt()
        self.adapter.adapt(
            "claude", "SubagentStart",
            self.subagent_payload("claude", "SubagentStart"),
        )
        result = self.adapter.adapt("claude", "Stop", {
            **self.prompt_payload(), "hook_event_name": "Stop",
        })
        self.assertEqual(result.lifecycle["status"], "deferred_active_work")

    def test_leaked_child_stops_holding_the_parent_after_the_supervisor_age(self):
        self.start("claude")
        self.prompt()
        self.adapter.adapt("claude", "SubagentStart",
                           self.subagent_payload("claude", "SubagentStart"))
        for minutes, expected in ((119, "deferred_active_work"), (2, "observed")):
            self.clock.advance(minutes=minutes)
            result = self.adapter.adapt("claude", "Stop", {
                **self.prompt_payload(), "hook_event_name": "Stop"})
            self.assertEqual(result.lifecycle["status"], expected)

    def test_a_late_registration_does_not_make_a_leaked_child_look_alive(self):
        self.start("claude")
        self.prompt()
        child = self.adapter.adapt("claude", "SubagentStart", self.subagent_payload(
            "claude", "SubagentStart")).lifecycle["handle"]
        self.clock.advance(hours=3)
        self.store.record_registered(child, "session-late", None)
        result = self.adapter.adapt("claude", "Stop", {
            **self.prompt_payload(), "hook_event_name": "Stop"})
        self.assertEqual(result.lifecycle["status"], "observed")

    def test_leaked_tool_call_stops_holding_the_turn_after_the_supervisor_age(self):
        started = self.start("claude")
        self.prompt()
        self.pre("claude", "Bash", {"command": "x"})
        for minutes, expected in ((119, "deferred_active_work"), (2, "observed")):
            self.clock.advance(minutes=minutes)
            result = self.adapter.adapt("claude", "Stop", {
                **self.prompt_payload(), "hook_event_name": "Stop"})
            self.assertEqual(result.lifecycle["status"], expected)
        execution = self.store.get_execution(started["handle"])
        self.assertFalse(self.store.has_active_tool_operations(
            execution.handle, execution.run_generation))

    @staticmethod
    def tool_result_line(call):
        return json.dumps({"type": "user", "message": {"content": [{
            "type": "tool_result", "tool_use_id": call, "is_error": True,
            "content": "PreToolUse:Bash hook error: Blocked",
        }]}}) + "\n"

    def denied_call_transcript(self, call):
        transcript = self.root / "session.jsonl"
        transcript.write_text(self.tool_result_line(call))
        return str(transcript)

    def test_watch_rereads_a_transcript_that_redaction_replaced(self):
        path = self.root / "session.jsonl"
        path.write_text("x" * 4096 + "\n")
        watch = ResultWatch(str(path))
        self.assertEqual(watch.answered(["denied-1"]), set())
        replaced = self.root / "redacted.jsonl"
        replaced.write_text(self.tool_result_line("denied-1"))
        os.replace(replaced, path)
        self.assertEqual(watch.answered(["denied-1"]), {"denied-1"})

    def test_a_call_another_hook_denied_does_not_defer_the_turn_stop(self):
        started = self.start("claude")
        self.prompt()
        self.pre("claude", "Bash", {"command": "x"}, call="denied-1")
        result = self.adapter.adapt("claude", "Stop", {
            **self.prompt_payload(), "hook_event_name": "Stop",
            "transcript_path": self.denied_call_transcript("denied-1"),
        })
        self.assertEqual(result.lifecycle["status"], "observed")
        self.assertFalse(self.store.tool_operation(started["handle"], "denied-1")["active"])

    def test_supervisor_of_a_denied_call_exits_without_sleeping(self):
        started = self.start("claude")
        self.prompt()
        self.pre("claude", "Bash", {"command": "x"}, call="denied-1")
        with mock.patch("lib.kanban_work.queue.time.sleep") as sleep:
            result = self.queue.supervise(started["handle"], "denied-1",
                                          self.denied_call_transcript("denied-1"))
        sleep.assert_not_called()
        self.assertEqual(result["iterations"], 0)
        self.assertFalse(self.store.tool_operation(started["handle"], "denied-1")["active"])

    def test_codex_child_tools_correlate_with_child_turn_not_parent_turn(self):
        self.start("codex")
        self.prompt("codex", turn="parent-turn")
        child = self.adapter.adapt(
            "codex", "SubagentStart",
            self.subagent_payload("codex", "SubagentStart", turn="child-turn"),
        ).lifecycle
        read = self.pre(
            "codex", "mcp__kanban__list_tickets", {}, agent="agent-1", turn="child-turn",
        )
        with mock.patch.object(
            self.ingress, "settle_turn", wraps=self.ingress.settle_turn
        ) as settle:
            claim = self.pre(
                "codex", "mcp__kanban__claim_ticket", {"ticket": "KANBAN-2"},
                agent="agent-1", turn="child-turn", call="child-claim",
            )
        self.assertEqual(read.output, {})
        self.assertEqual(claim.output, {})
        settle.assert_called_once_with(child["handle"])
        self.assertTrue(self.store.tool_operation(child["handle"], "child-claim")["active"])

    def test_delayed_child_start_after_codex_resume_cannot_select_latest_parent(self):
        self.start("codex")
        self.prompt("codex", turn="parent-old")
        self.start("codex", source="resume")
        self.prompt("codex", turn="parent-new")
        with self.assertRaisesRegex(BridgeError, "cannot correlate SubagentStart"):
            self.adapter.adapt(
                "codex", "SubagentStart",
                self.subagent_payload("codex", "SubagentStart", turn="child-old",
                                      agent="delayed-child"),
            )
        self.assertEqual(
            self.store.executions_for_native("codex", "native-a", "delayed-child"), []
        )

    def test_delayed_claude_child_stop_cannot_end_new_generation_child(self):
        self.start("claude")
        self.prompt(turn="old-turn")
        old = self.adapter.adapt(
            "claude", "SubagentStart",
            self.subagent_payload("claude", "SubagentStart", turn="old-turn"),
        ).lifecycle
        self.start("claude", source="resume")
        self.prompt(turn="new-turn")
        new = self.adapter.adapt(
            "claude", "SubagentStart",
            self.subagent_payload("claude", "SubagentStart", turn="new-turn"),
        ).lifecycle
        delayed = self.adapter.adapt(
            "claude", "SubagentStop",
            self.subagent_payload("claude", "SubagentStop", turn="old-turn"),
        )
        self.assertEqual(delayed.lifecycle["status"], "dropped_old_generation")
        self.assertEqual(self.store.get_execution(old["handle"]).state, "ended")
        self.assertNotEqual(self.store.get_execution(new["handle"]).state, "ended")

    def test_unambiguous_session_end_journals_children_before_parent(self):
        parent = self.start("claude", session="final-parent")
        self.prompt(session="final-parent", turn="final-turn")
        child = self.adapter.adapt(
            "claude", "SubagentStart",
            self.subagent_payload("claude", "SubagentStart", session="final-parent",
                                  turn="final-turn"),
        ).lifecycle
        self.adapter.adapt("claude", "SessionEnd", {
            "session_id": "final-parent", "hook_event_name": "SessionEnd",
            "reason": "completed", "cwd": "/tmp/repo",
            "transcript_path": "/tmp/final-parent.jsonl",
        })
        self.assertEqual(self.store.get_execution(child["handle"]).state, "ended")
        self.assertEqual(self.store.get_execution(parent["handle"]).state, "ended")
        self.assertEqual([row.kind for row in self.queue.pending(child["handle"])],
                         ["register", "end"])
        self.assertEqual([row.kind for row in self.queue.pending(parent["handle"])],
                         ["register", "end"])
        ends = [row.row_id for row in self.queue.pending() if row.kind == "end"]
        child_end = [row.row_id for row in self.queue.pending(child["handle"])
                     if row.kind == "end"]
        self.assertEqual(ends[0], child_end[0])
        self.assertEqual(
            self.store.active_child_executions("claude", "final-parent"), []
        )

    def test_kanban_post_command_is_not_rewritten(self):
        self.start("claude")
        self.prompt()
        command = "kanban-post --done KANBAN-2 --evidence ok"
        result = self.pre("claude", "Bash", {"command": command}, call="post-claude")
        self.assertNotEqual(result.output.get("hookSpecificOutput", {}).get("permissionDecision"), "deny")
        self.assertNotIn("updatedInput", result.output.get("hookSpecificOutput", {}))
        self.start("codex")
        self.prompt("codex")
        result = self.pre("codex", "Bash", {"command": command}, call="post-codex")
        self.assertEqual(result.output, {})

    def test_codex_leaves_ordinary_legacy_commands_available(self):
        self.start("codex")
        commands = [
            'kanban-post "follow-up" --repo aiCodingBaseSetup',
            "kanban-post --comment AICODINGBASESETUP-2 progress",
            "kanban-post --list-tickets",
            "kanban-post --selftest",
        ]
        for index, command in enumerate(commands):
            with self.subTest(command=command):
                result = self.pre(
                    "codex", "Bash", {"command": command}, call=f"ordinary-{index}"
                )
                self.assertEqual(result.output, {})

    def test_session_end_without_generation_correlation_fails_closed_after_resume(self):
        self.start("claude")
        self.start("claude", source="resume")
        with self.assertRaisesRegex(BridgeError, "cannot correlate SessionEnd"):
            self.adapter.adapt("claude", "SessionEnd", {
                "session_id": "native-a", "hook_event_name": "SessionEnd",
                "reason": "completed", "cwd": "/tmp/repo",
            })

    def test_restarted_claude_tool_finish_closes_the_live_scoped_call(self):
        self.start("claude")
        self.prompt("claude")
        self.pre("claude", "Read", {"path": "README.md"}, call="t")
        self.adapter.adapt("claude", "PostToolUse", self.tool_payload(
            "Read", {"path": "README.md"}, call="t", event="PostToolUse",
        ))
        live = self.start("claude", source="resume")
        self.prompt("claude", turn="turn-2")
        started = self.pre(
            "claude", "Read", {"path": "README.md"}, call="t", turn="turn-2",
        )
        finished = self.adapter.adapt("claude", "PostToolUse", dict(
            self.tool_payload(
                "Read", {"path": "README.md"}, call="t", turn="turn-2",
                event="PostToolUse",
            ),
            transcript_path="/tmp/native-a.jsonl",
        ))
        self.assertEqual(started.lifecycle["handle"], live["handle"])
        self.assertEqual(finished.lifecycle["handle"], live["handle"])
        self.assertFalse(self.store.tool_operation(live["handle"], "t")["active"])

    def test_session_end_reconciles_a_single_unambiguous_generation(self):
        started = self.start("claude", session="single")
        result = self.adapter.adapt("claude", "SessionEnd", {
            "session_id": "single", "hook_event_name": "SessionEnd",
            "reason": "completed", "cwd": "/tmp/repo",
            "transcript_path": "/tmp/single.jsonl",
        })
        self.assertEqual(result.lifecycle["handle"], started["handle"])
        self.assertEqual(self.store.get_execution(started["handle"]).state, "ended")

    def test_hook_outputs_never_echo_prompt_or_tool_response_text(self):
        self.start("codex")
        prompt = self.prompt_payload("codex")
        prompt["prompt"] = "sensitive prompt fixture"
        result = self.adapter.adapt("codex", "UserPromptSubmit", prompt)
        self.assertNotIn("sensitive prompt fixture", json.dumps(result.output))


class CursorAdapterTests(unittest.TestCase):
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

    def payload(self, event, *, conversation="conv-a", generation="gen-a", **extra):
        return {
            "conversation_id": conversation,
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

    def prompt(self, generation="gen-a"):
        return self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation=generation, prompt="fixture prompt",
            attachments=[],
        ))

    def pre(self, tool, tool_input, *, call="call-7", generation="gen-a"):
        return self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation=generation, tool_use_id=call,
            tool_name=tool, tool_input=tool_input,
        ))

    def test_session_start_refuses_multi_root_and_returns_native_cursor_context(self):
        bad = self.payload(
            "sessionStart", session_id="conv-a", is_background_agent=False,
            workspace_roots=[str(self.checkout), "/tmp/other"],
        )
        with self.assertRaisesRegex(BridgeError, "exactly one workspace root"):
            self.adapter.adapt("sessionStart", bad)

        result = self.start()
        self.assertEqual(result.output["env"]["KANBAN_WORK_HANDLE"], result.lifecycle["handle"])
        self.assertEqual(
            result.output["additional_context"],
            f"Kanban workflow\n\nKanban work handle: {result.lifecycle['handle']}",
        )
        execution = self.store.get_execution(result.lifecycle["handle"])
        self.assertEqual(execution.native_session_id, "conv-a")
        self.assertTrue(execution.lifecycle_capable)

    def test_background_session_uses_conversation_as_its_own_native_identity(self):
        result = self.start(is_background_agent=True)
        execution = self.store.get_execution(result.lifecycle["handle"])
        self.assertEqual(execution.native_session_id, "conv-a")
        self.assertIsNone(execution.subagent_id)

    def test_generation_changes_order_prompts_without_retargeting_the_run(self):
        started = self.start().lifecycle
        self.prompt("gen-a")
        self.prompt("gen-b")
        self.assertEqual(
            self.store.current_execution("cursor", "conv-a", None).run_generation,
            started["run_generation"],
        )
        self.assertIsNotNone(self.store.native_event(
            "cursor",
            self.adapter._scoped_prompt_event_id(
                "conv-a", "gen-a", started["run_generation"]
            ),
        ))
        self.assertIsNotNone(self.store.native_event(
            "cursor",
            self.adapter._scoped_prompt_event_id(
                "conv-a", "gen-b", started["run_generation"]
            ),
        ))

    def test_claim_tool_is_denied_only_while_an_earlier_stop_is_unsettled(self):
        handle = self.start().lifecycle["handle"]
        self.prompt()
        with mock.patch.object(self.ingress, "settle_turn", return_value=False) as settle:
            denied = self.pre("MCP:claim_ticket", {"ticket": "KANBAN-2"}, call="claim-0")
        self.assertEqual(denied.output, {
            "permission": "deny", "agent_message": UNSETTLED_STOP,
            "user_message": UNSETTLED_STOP,
        })
        settle.assert_called_once_with(handle)
        self.assertIsNone(self.store.tool_operation(handle, "claim-0"))

        with mock.patch.object(self.ingress, "settle_turn", return_value=True) as settle:
            allowed = self.pre("MCP:claim_ticket", "not-an-object", call="claim-1")
        self.assertEqual(allowed.output, {"permission": "allow"})
        settle.assert_called_once_with(handle)
        self.assertTrue(self.store.tool_operation(handle, "claim-1")["active"])

    def test_generic_pre_tool_leaves_other_mcp_tools_available_without_settling(self):
        handle = self.start().lifecycle["handle"]
        self.prompt()
        cases = [
            ("MCP:github_search", {"query": "cursor hooks"}),
            ("MCP:complete_ticket", {"handle": "not-a-uuid"}),
            ("MCP:release_ticket", "not-an-object"),
        ]
        with mock.patch.object(self.ingress, "settle_turn", return_value=False) as settle:
            for index, (tool, args) in enumerate(cases):
                with self.subTest(tool=tool):
                    result = self.pre(tool, args, call=f"other-{index}")
                    self.assertEqual(result.output, {"permission": "allow"})
                    self.assertTrue(
                        self.store.tool_operation(handle, f"other-{index}")["active"]
                    )
        settle.assert_not_called()

    def test_before_submit_prompt_settles_the_previous_turn(self):
        handle = self.start().lifecycle["handle"]
        self.prompt("gen-a")
        self.adapter.adapt("stop", self.payload("stop", status="completed", loop_count=0))
        self.assertEqual(len(self.store.unsettled_stops(handle)), 1)
        with mock.patch.object(
            self.ingress, "settle_turn", wraps=self.ingress.settle_turn
        ) as settle:
            self.prompt("gen-b")
        settle.assert_called_once_with(handle)
        self.assertEqual(self.store.unsettled_stops(handle), [])

    def test_matching_generic_post_success_and_failure_close_original_calls(self):
        handle = self.start().lifecycle["handle"]
        self.prompt()
        for event, call, extra in (
            ("postToolUse", "ok-call", {"tool_output": "{}", "duration": 2}),
            ("postToolUseFailure", "bad-call", {
                "error_message": "failed", "failure_type": "error",
                "duration": 3, "is_interrupt": False,
            }),
        ):
            self.pre("Read", {"path": "README.md"}, call=call)
            result = self.adapter.adapt(event, self.payload(
                event, tool_use_id=call, tool_name="Read",
                tool_input={"path": "README.md"}, **extra,
            ))
            self.assertEqual(result.output, {})
            self.assertFalse(self.store.tool_operation(handle, call)["active"])

    def test_delayed_post_uses_journaled_generation_and_never_latest(self):
        old = self.start().lifecycle
        self.prompt("gen-old")
        self.pre("Read", {"path": "README.md"}, call="delayed", generation="gen-old")
        self.adapter._record(
            "cursor", "end", self.store.get_execution(old["handle"]), "end-old"
        )
        self.adapter.adapt("sessionStart", self.payload(
            "sessionStart", conversation="conv-a", generation="gen-new",
            session_id="conv-a", is_background_agent=False,
            transcript_path="/tmp/new-transcript",
        ))
        result = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-old", tool_use_id="delayed",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
        ))
        self.assertEqual(result.lifecycle["handle"], old["handle"])

    def test_precompact_records_activity_while_stop_releases_when_idle(self):
        handle = self.start().lifecycle["handle"]
        self.prompt()
        compact = self.adapter.adapt("preCompact", self.payload(
            "preCompact", trigger="auto", context_usage_percent=85,
        ))
        self.assertEqual(compact.lifecycle["handle"], handle)
        self.assertNotEqual(self.store.get_execution(handle).state, "ended")
        stopped = self.adapter.adapt("stop", self.payload(
            "stop", status="completed", loop_count=0,
        ))
        self.assertEqual(stopped.lifecycle["handle"], handle)

    def test_subagent_stop_without_id_neither_invents_child_nor_releases_parent(self):
        parent = self.start().lifecycle
        self.prompt()
        child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", subagent_id="child-1", subagent_type="generalPurpose",
            task="inspect", parent_conversation_id="conv-a", tool_call_id="task-1",
            subagent_model="fixture", is_parallel_worker=False,
        )).lifecycle
        result = self.adapter.adapt("subagentStop", self.payload(
            "subagentStop", subagent_type="generalPurpose", status="completed",
            task="inspect", description="inspect", summary="done", duration_ms=1,
            message_count=1, tool_call_count=0, loop_count=0, modified_files=[],
            agent_transcript_path=None,
        ))
        self.assertEqual(result.lifecycle["status"], "unsupported_child_correlation")
        self.assertNotEqual(self.store.get_execution(child["handle"]).state, "ended")
        self.assertNotEqual(self.store.get_execution(parent["handle"]).state, "ended")
        stopped = self.adapter.adapt("stop", self.payload(
            "stop", status="completed", loop_count=0,
        ))
        self.assertEqual(stopped.lifecycle["status"], "deferred_active_work")

    def test_session_end_is_fire_and_forget_and_ends_children_before_parent(self):
        parent = self.start().lifecycle
        self.prompt()
        child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", subagent_id="child-end", subagent_type="generalPurpose",
            task="inspect", parent_conversation_id="conv-a", tool_call_id="task-end",
            subagent_model="fixture", is_parallel_worker=False,
        )).lifecycle
        result = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", session_id="conv-a", reason="completed", duration_ms=1,
            is_background_agent=False, final_status="completed",
        ))
        self.assertEqual(result.output, {})
        self.assertEqual(self.store.get_execution(child["handle"]).state, "ended")
        self.assertEqual(self.store.get_execution(parent["handle"]).state, "ended")

    def test_session_end_selects_new_generation_after_retained_old_generation(self):
        old = self.start().lifecycle
        self.prompt("gen-a")
        self.adapter._record(
            "cursor", "end", self.store.get_execution(old["handle"]), "end-old"
        )
        new = self.adapter.adapt("sessionStart", self.payload(
            "sessionStart", generation="gen-new", session_id="conv-a",
            is_background_agent=False, composer_mode="agent",
            transcript_path="/tmp/new-generation",
        )).lifecycle
        self.prompt("gen-new")
        child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-new", subagent_id="child-new",
            subagent_type="generalPurpose", task="inspect",
            parent_conversation_id="conv-a", tool_call_id="task-new",
            subagent_model="fixture", is_parallel_worker=False,
        )).lifecycle

        result = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-new", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
        ))
        self.assertEqual(result.lifecycle["handle"], new["handle"])
        self.assertEqual(self.store.get_execution(child["handle"]).state, "ended")
        self.assertEqual(self.store.get_execution(new["handle"]).state, "ended")

    def test_restart_reusing_generation_id_binds_the_new_handle(self):
        # Failure: a Cursor restart that keeps the same generation_id used to
        # mint a new handle, then 409 on the old prompt receipt, so later
        # tools and Kanban writes stayed on the ended handle.
        old = self.start(transcript_path="/tmp/cursor-old").lifecycle
        self.prompt("gen-a")
        started = self.pre(
            "Read", {"path": "README.md"}, call="before-restart", generation="gen-a"
        )
        self.assertEqual(started.lifecycle["handle"], old["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-old",
        ))
        new = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-new"
        )
        self.assertNotEqual(new.lifecycle["handle"], old["handle"])
        self.assertEqual(
            new.output["additional_context"],
            f"Kanban workflow\n\nKanban work handle: {new.lifecycle['handle']}",
        )
        prompt = self.prompt("gen-a")
        self.assertEqual(prompt.lifecycle["handle"], new.lifecycle["handle"])
        self.assertEqual(
            prompt.output["additional_context"],
            f"Kanban work handle: {new.lifecycle['handle']}",
        )
        tool = self.pre(
            "Read", {"path": "README.md"}, call="after-restart", generation="gen-a"
        )
        self.assertEqual(tool.lifecycle["handle"], new.lifecycle["handle"])
        delayed = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="before-restart",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
        ))
        self.assertEqual(delayed.lifecycle["handle"], old["handle"])
        replay = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-old",
        ))
        self.assertEqual(replay.lifecycle["status"], "dropped_old_generation")
        self.assertEqual(replay.lifecycle["handle"], old["handle"])
        self.assertNotEqual(
            self.store.get_execution(new.lifecycle["handle"]).state, "ended"
        )
        with self.assertRaisesRegex(BridgeError, "one Cursor generation"):
            self.adapter.adapt("sessionEnd", self.payload(
                "sessionEnd", generation="gen-a", session_id="conv-a",
                reason="completed", duration_ms=1, is_background_agent=False,
                final_status="completed",
            ))
        self.assertNotEqual(
            self.store.get_execution(new.lifecycle["handle"]).state, "ended"
        )
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="after-restart",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
        ))
        stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-new",
        ))
        self.assertEqual(stop.lifecycle["handle"], new.lifecycle["handle"])
        self.assertEqual(len(self.store.unsettled_stops(new.lifecycle["handle"])), 1)
        live_end = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-new",
        ))
        self.assertEqual(live_end.lifecycle["handle"], new.lifecycle["handle"])
        self.assertEqual(
            self.store.get_execution(new.lifecycle["handle"]).state, "ended"
        )

        same = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-same"
        )
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-same",
        ))
        replacement = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-same"
        )
        self.prompt("gen-a")
        again = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-same",
        ))
        self.assertEqual(again.lifecycle["handle"], replacement.lifecycle["handle"])
        self.assertEqual(
            self.store.get_execution(replacement.lifecycle["handle"]).state, "ended"
        )
        self.assertNotEqual(same.lifecycle["handle"], replacement.lifecycle["handle"])

    def test_delayed_old_generation_events_do_not_bind_to_the_live_restart(self):
        # Failure: a delayed tool or child start from an ended generation
        # used to attach to the replacement session and let a later end
        # kill that live handle.
        old = self.start(transcript_path="/tmp/cursor-old").lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-old",
        ))
        new = self.start(
            generation="gen-b", transcript_path="/tmp/cursor-new"
        ).lifecycle
        self.prompt("gen-b")
        late = self.pre(
            "Read", {"path": "README.md"}, call="late-old", generation="gen-a"
        )
        self.assertEqual(late.lifecycle["handle"], old["handle"])
        self.assertEqual(late.lifecycle["status"], "dropped_ended_generation")
        with self.assertRaisesRegex(BridgeError, "active parent generation"):
            self.adapter.adapt("subagentStart", self.payload(
                "subagentStart", generation="gen-a", subagent_id="late-child",
                subagent_type="generalPurpose", task="inspect",
                parent_conversation_id="conv-a", tool_call_id="task-late",
                subagent_model="fixture", is_parallel_worker=False,
            ))
        unknown = self.pre(
            "Read", {"path": "README.md"}, call="unknown", generation="gen-never"
        )
        self.assertIsNone(unknown.lifecycle)
        self.assertIsNone(self.store.tool_operation(new["handle"], "unknown"))
        with self.assertRaisesRegex(BridgeError, "delayed Cursor prompt"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="gen-a", prompt="stale",
                attachments=[], transcript_path="/tmp/cursor-new",
            ))
        late_tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="late-path",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-new",
        ))
        self.assertEqual(late_tool.lifecycle["handle"], old["handle"])
        self.assertEqual(late_tool.lifecycle["status"], "dropped_ended_generation")
        ended = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-old",
        ))
        self.assertEqual(ended.lifecycle["handle"], old["handle"])
        self.assertNotEqual(self.store.get_execution(new["handle"]).state, "ended")
        stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-new",
        ))
        self.assertEqual(stop.lifecycle["handle"], old["handle"])
        self.assertEqual(stop.lifecycle["status"], "dropped_old_generation")
        self.assertEqual(self.store.unsettled_stops(new["handle"]), [])
        live_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-b", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-new",
        ))
        self.assertEqual(live_stop.lifecycle["handle"], new["handle"])
        replay_claim = self.pre(
            "MCP:claim_ticket", {"ticket": "KANBAN-2"},
            call="late-old", generation="gen-a",
        )
        self.assertEqual(replay_claim.output["permission"], "allow")
        self.assertEqual(len(self.store.unsettled_stops(new["handle"])), 1)

    def test_conversation_transcript_restart_does_not_revive_the_ended_start(self):
        # Failure: Cursor resolves one transcript path per conversation, so a
        # restart can reuse that path after the first start had none. A delayed
        # end or start replay must not bind the replacement run.
        old = self.start().lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/conversation",
        ))
        new = self.start(
            generation="gen-b", transcript_path="/tmp/conversation"
        )
        self.assertNotEqual(new.lifecycle["handle"], old["handle"])
        self.prompt("gen-b")
        replay = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/conversation",
        ))
        self.assertEqual(replay.lifecycle["handle"], old["handle"])
        self.assertNotEqual(
            self.store.get_execution(new.lifecycle["handle"]).state, "ended"
        )
        retry = self.start(
            generation="gen-b", transcript_path="/tmp/conversation"
        )
        self.assertEqual(retry.lifecycle["handle"], new.lifecycle["handle"])
        with self.assertRaisesRegex(BridgeError, "delayed Cursor prompt"):
            self.start(generation="gen-a", transcript_path="/tmp/conversation")
        self.assertIsNone(
            self.store.native_event(
                "cursor",
                self.adapter._scoped_prompt_event_id(
                    "conv-a", "gen-a", new.lifecycle["run_generation"]
                ),
            )
        )
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-b", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/conversation",
        ))
        restarted = self.adapter.adapt("sessionStart", self.payload(
            "sessionStart", generation="gen-h", session_id="conv-a",
            is_background_agent=False, composer_mode="agent",
        ))
        self.assertNotEqual(restarted.lifecycle["handle"], old["handle"])
        self.assertNotEqual(restarted.lifecycle["handle"], new.lifecycle["handle"])
        self.assertIsNone(
            self.store.native_event(
                "cursor",
                self.adapter._scoped_prompt_event_id(
                    "conv-a", "gen-h", old["run_generation"]
                ),
            )
        )

    def test_round_six_events_stay_on_the_owning_run(self):
        first = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-old"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-old",
        ))
        second = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-old"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-old",
        ))
        live = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-new"
        ).lifecycle
        self.prompt("gen-a")
        replay = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-old",
        ))
        self.assertEqual(replay.lifecycle["handle"], first["handle"])
        self.assertNotEqual(self.store.get_execution(live["handle"]).state, "ended")
        late = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="late-old",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-old",
        ))
        self.assertIsNone(late.lifecycle)
        self.assertIsNone(self.store.tool_operation(live["handle"], "late-old"))
        with self.assertRaisesRegex(BridgeError, "one Cursor generation"):
            self.adapter.adapt("subagentStart", self.payload(
                "subagentStart", generation="gen-a", subagent_id="late-child",
                subagent_type="generalPurpose", task="inspect",
                parent_conversation_id="conv-a", tool_call_id="task-late",
                subagent_model="fixture", is_parallel_worker=False,
                transcript_path="/tmp/cursor-old",
            ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-new",
        ))
        with self.assertRaisesRegex(BridgeError, "delayed Cursor prompt"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="gen-a", prompt="stale",
                attachments=[], transcript_path="/tmp/cursor-old",
            ))
        self.assertEqual(len(self.store.unsettled_stops(live["handle"])), 1)
        self.assertNotEqual(first["handle"], second["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-new",
        ))

        ended = self.start(
            generation="gen-b", transcript_path="/tmp/cursor-claim-old"
        ).lifecycle
        self.prompt("gen-b")
        self.pre("Read", {"path": "README.md"}, call="tool-1", generation="gen-b")
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-b", tool_use_id="tool-1",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-b", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-claim-old",
        ))
        replacement = self.start(
            generation="gen-c", transcript_path="/tmp/cursor-claim-new"
        ).lifecycle
        self.prompt("gen-c")
        with mock.patch.object(self.ingress, "settle_turn", return_value=False):
            denied = self.adapter.adapt("preToolUse", self.payload(
                "preToolUse", generation="gen-c", tool_use_id="tool-1",
                tool_name="MCP:claim_ticket", tool_input={"ticket": "KANBAN-2"},
                kanban_work_handle=replacement["handle"],
            ))
        self.assertEqual(denied.output["permission"], "deny")
        self.assertIsNone(self.store.tool_operation(replacement["handle"], "tool-1"))
        reused = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-c", tool_use_id="tool-1",
            tool_name="Read", tool_input={"path": "README.md"},
            kanban_work_handle=replacement["handle"],
        ))
        self.assertEqual(reused.lifecycle["handle"], replacement["handle"])
        finished = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-c", tool_use_id="tool-1",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            kanban_work_handle=replacement["handle"],
        ))
        self.assertEqual(finished.lifecycle["handle"], replacement["handle"])
        self.assertFalse(
            self.store.tool_operation(replacement["handle"], "tool-1")["active"]
        )
        self.assertEqual(self.store.get_execution(ended["handle"]).state, "ended")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-c", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-claim-new",
        ))

        self.start(generation="gen-a", transcript_path="/tmp/cursor-same")
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-same",
        ))
        self.start(generation="gen-a", transcript_path="/tmp/cursor-same")
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-same",
        ))
        live_same = self.start(
            generation="gen-b", transcript_path="/tmp/cursor-same"
        ).lifecycle
        with self.assertRaisesRegex(BridgeError, "delayed Cursor prompt"):
            self.start(generation="gen-a", transcript_path="/tmp/cursor-same")
        self.assertNotEqual(
            self.store.get_execution(live_same["handle"]).state, "ended"
        )

    def test_pre_upgrade_and_expired_starts_can_restart(self):
        live = self.start(
            generation="gen-live", transcript_path="/tmp/cursor-live"
        ).lifecycle
        db = sqlite3.connect(self.store.path)
        db.execute(
            "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
            ("cursor", self.adapter._latest_start_event_id(
                "conv-a", "/tmp/cursor-live"
            )),
        )
        db.commit()
        db.close()
        retry = self.start(
            generation="gen-live", transcript_path="/tmp/cursor-live"
        )
        self.assertEqual(retry.lifecycle["handle"], live["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-live", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-live",
        ))

        first = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-chain"
        ).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-chain",
        ))
        second = self.start(
            generation="gen-b", transcript_path="/tmp/cursor-chain"
        ).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-b", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-chain",
        ))
        root_id = self.adapter._existing_start_event_id(
            "conv-a", "/tmp/cursor-chain", first["handle"]
        )
        db = sqlite3.connect(self.store.path)
        deleted = db.execute(
            "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
            ("cursor", root_id),
        ).rowcount
        db.commit()
        db.close()
        self.assertEqual(deleted, 1)
        self.assertIsNone(self.store.native_event("cursor", root_id))
        restarted = self.start(
            generation="gen-c", transcript_path="/tmp/cursor-chain"
        )
        self.assertNotEqual(restarted.lifecycle["handle"], first["handle"])
        self.assertNotEqual(restarted.lifecycle["handle"], second["handle"])
        self.assertEqual(restarted.lifecycle["status"], "minted")

    def test_round_seven_resume_and_run_handle_keep_events_apart(self):
        started = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-resume"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-resume",
            kanban_work_handle=started["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-resume",
            kanban_work_handle=started["handle"],
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-resume", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-resume",
        ))
        self.assertNotEqual(resumed.lifecycle["handle"], started["handle"])
        self.assertEqual(
            resumed.output["additional_context"],
            f"Kanban workflow\n\nKanban work handle: {resumed.lifecycle['handle']}",
        )
        with self.assertRaisesRegex(BridgeError, "delayed Cursor prompt"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="gen-a", prompt="stale",
                attachments=[], transcript_path="/tmp/cursor-resume",
            ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-resume", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-resume",
            kanban_work_handle=resumed.lifecycle["handle"],
        ))

        first = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-stop"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-stop",
            kanban_work_handle=first["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-stop",
            kanban_work_handle=first["handle"],
        ))
        second = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-stop"
        ).lifecycle
        self.prompt("gen-a")
        live_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-stop",
            kanban_work_handle=second["handle"],
        ))
        self.assertEqual(live_stop.lifecycle["handle"], second["handle"])
        self.assertEqual(live_stop.lifecycle["status"], "observed")
        self.assertEqual(len(self.store.unsettled_stops(second["handle"])), 1)
        self.pre("Read", {"path": "README.md"}, call="tool-1", generation="gen-a")
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="tool-1",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            kanban_work_handle=second["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-stop",
            kanban_work_handle=second["handle"],
        ))
        third = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-stop"
        ).lifecycle
        self.prompt("gen-a")
        replay = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="tool-1",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-stop",
        ))
        self.assertEqual(replay.lifecycle["handle"], second["handle"])
        self.assertIsNone(self.store.tool_operation(third["handle"], "tool-1"))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-stop",
            kanban_work_handle=third["handle"],
        ))

        expired = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-expire"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-expire",
        ))
        live = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-expire"
        ).lifecycle
        self.prompt("gen-a")
        expired_prompt = self.adapter._scoped_prompt_event_id(
            "conv-a", "gen-a", expired["run_generation"]
        )
        db = sqlite3.connect(self.store.path)
        deleted = db.execute(
            "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
            ("cursor", expired_prompt),
        ).rowcount
        db.commit()
        db.close()
        self.assertEqual(deleted, 1)
        self.assertIsNone(self.store.native_event("cursor", expired_prompt))
        replay_end = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-expire",
        ))
        self.assertEqual(replay_end.lifecycle["handle"], expired["handle"])
        self.assertNotEqual(self.store.get_execution(live["handle"]).state, "ended")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-expire",
            kanban_work_handle=live["handle"],
        ))

        rooted = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-roots"
        ).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-roots",
        ))
        latest = self.store.native_event(
            "cursor",
            self.adapter._latest_start_event_id("conv-a", "/tmp/cursor-roots"),
        )
        start_id = latest["result"]["start_id"]
        db = sqlite3.connect(self.store.path)
        for event_id in (
            start_id,
            self.adapter._latest_start_event_id("conv-a", "/tmp/cursor-roots"),
        ):
            deleted = db.execute(
                "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
                ("cursor", event_id),
            ).rowcount
            self.assertEqual(deleted, 1)
        db.commit()
        db.close()
        self.assertIsNone(self.store.native_event("cursor", start_id))
        self.assertIsNone(self.store.native_event(
            "cursor",
            self.adapter._latest_start_event_id("conv-a", "/tmp/cursor-roots"),
        ))
        restarted = self.start(
            generation="gen-b", transcript_path="/tmp/cursor-roots"
        )
        self.assertNotEqual(restarted.lifecycle["handle"], rooted["handle"])
        self.assertEqual(restarted.lifecycle["status"], "minted")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-b", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-roots",
        ))

        ended = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-appear"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=10, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-appear",
        ))
        appearing = self.start(generation="gen-a").lifecycle
        self.prompt("gen-a")
        ended_live = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=11, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-appear",
        ))
        self.assertEqual(ended_live.lifecycle["handle"], appearing["handle"])
        self.assertEqual(
            self.store.get_execution(appearing["handle"]).state, "ended"
        )
        self.assertEqual(self.store.get_execution(ended["handle"]).state, "ended")

    def test_round_eight_hints_and_unique_owners_keep_live_runs(self):
        old = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-hint"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-hint",
        ))
        live = self.start(generation="gen-b").lifecycle
        self.prompt("gen-b")
        delayed = self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-hint",
        ))
        self.assertEqual(delayed.lifecycle["handle"], old["handle"])
        self.assertEqual(self.store.unsettled_stops(live["handle"]), [])
        with self.assertRaisesRegex(BridgeError, "one Cursor generation|captured run"):
            self.adapter.adapt("sessionEnd", self.payload(
                "sessionEnd", generation="gen-unknown", session_id="conv-a",
                reason="completed", duration_ms=9, is_background_agent=False,
                final_status="completed", transcript_path="/tmp/cursor-hint",
            ))
        self.assertNotEqual(self.store.get_execution(live["handle"]).state, "ended")
        replay = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-hint",
            kanban_work_handle=live["handle"],
        ))
        self.assertEqual(replay.lifecycle["handle"], old["handle"])
        self.assertNotEqual(self.store.get_execution(live["handle"]).state, "ended")
        tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-b", tool_use_id="live-tool",
            tool_name="Read", tool_input={"path": "README.md"},
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(tool.lifecycle["handle"], live["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-b", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed",
        ))

        ended = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-claim"
        ).lifecycle
        self.prompt("gen-a")
        self.pre("Read", {"path": "README.md"}, call="t1", generation="gen-a")
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="t1",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-claim",
        ))
        replacement = self.start(
            generation="gen-c", transcript_path="/tmp/cursor-claim-new"
        ).lifecycle
        self.prompt("gen-c")
        with mock.patch.object(self.ingress, "settle_turn", return_value=False):
            denied = self.pre(
                "MCP:claim_ticket", {"ticket": "KANBAN-2"},
                call="t1", generation="gen-c",
            )
        self.assertEqual(denied.output["permission"], "deny")
        self.assertEqual(self.store.get_execution(ended["handle"]).state, "ended")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-c", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-claim-new",
        ))

        first = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-stop"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-stop",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-stop",
        ))
        second = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-stop"
        ).lifecycle
        self.prompt("gen-a")
        live_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-stop",
        ))
        self.assertEqual(live_stop.lifecycle["handle"], second["handle"])
        self.assertEqual(live_stop.lifecycle["status"], "observed")
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="t1",
            tool_name="Read", tool_input={"path": "README.md"},
            kanban_work_handle=second["handle"],
        ))
        delayed_post = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="t1",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
        ))
        self.assertNotEqual(delayed_post.lifecycle["handle"], second["handle"])
        self.assertTrue(self.store.tool_operation(second["handle"], "t1")["active"])
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=1,
            transcript_path="/tmp/cursor-stop",
            kanban_work_handle=second["handle"],
        ))
        self.assertEqual(
            self.adapter.adapt("stop", self.payload(
                "stop", generation="gen-a", status="completed", loop_count=1,
                transcript_path="/tmp/cursor-stop",
                kanban_work_handle=second["handle"],
            )).lifecycle["status"],
            "deferred_active_work",
        )
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-stop",
            kanban_work_handle=second["handle"],
        ))

        appeared = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-appear-tool"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-appear-tool",
        ))
        current = self.start(generation="gen-a").lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="live",
            attachments=[], transcript_path="/tmp/cursor-appear-tool",
        ))
        live_tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="appear",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-appear-tool",
        ))
        self.assertEqual(live_tool.lifecycle["handle"], current["handle"])
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="appear",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            kanban_work_handle=current["handle"],
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-appear-tool",
            kanban_work_handle=current["handle"],
        ))
        with self.assertRaisesRegex(BridgeError, "delayed Cursor prompt"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="gen-a", prompt="stale",
                attachments=[], transcript_path="/tmp/cursor-appear-tool",
                kanban_work_handle=appeared["handle"],
            ))
        self.assertEqual(len(self.store.unsettled_stops(current["handle"])), 1)
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-appear-tool",
            kanban_work_handle=current["handle"],
        ))

        with self.assertRaisesRegex(BridgeError, "exactly one workspace root"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="gen-multi", prompt="x",
                attachments=[],
                workspace_roots=[str(self.checkout), "/tmp/other"],
            ))

    def test_round_nine_resume_and_receipts_keep_the_owning_run(self):
        started = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-cli"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-cli",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-cli",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-cli",
        ))
        ended = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-cli",
        ))
        self.assertEqual(ended.lifecycle["handle"], resumed.lifecycle["handle"])
        self.assertEqual(
            self.store.get_execution(resumed.lifecycle["handle"]).state, "ended"
        )
        self.assertEqual(self.store.get_execution(started["handle"]).state, "ended")

        first = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-receipt"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-receipt",
        ))
        second = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-receipt-live"
        ).lifecycle
        self.prompt("gen-a")
        replay = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-receipt",
            kanban_work_handle=second["handle"],
        ))
        self.assertEqual(replay.lifecycle["handle"], first["handle"])
        self.assertNotEqual(self.store.get_execution(second["handle"]).state, "ended")
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-receipt",
        ))
        self.assertEqual(self.store.unsettled_stops(second["handle"]), [])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-receipt-live",
            kanban_work_handle=second["handle"],
        ))

        ended_tx = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-missing"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-missing",
        ))
        bare = self.start(generation="gen-a").lifecycle
        self.prompt("gen-a")
        replay_missing = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-missing",
            kanban_work_handle=ended_tx["handle"],
        ))
        self.assertEqual(replay_missing.lifecycle["handle"], ended_tx["handle"])
        self.assertNotEqual(self.store.get_execution(bare["handle"]).state, "ended")
        with mock.patch.dict(os.environ, {"KANBAN_WORK_HANDLE": bare["handle"]}):
            with self.assertRaisesRegex(BridgeError, "one Cursor generation|captured run"):
                self.adapter.adapt("sessionEnd", self.payload(
                    "sessionEnd", generation="gen-unknown", session_id="conv-a",
                    reason="completed", duration_ms=9, is_background_agent=False,
                    final_status="completed",
                    transcript_path="/tmp/cursor-missing",
                ))
        self.assertNotEqual(self.store.get_execution(bare["handle"]).state, "ended")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed", kanban_work_handle=bare["handle"],
        ))

        old = self.start(
            generation="g1", transcript_path="/tmp/cursor-scope"
        ).lifecycle
        self.prompt("g1")
        self.pre("Read", {"path": "README.md"}, call="t", generation="g1")
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g1", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g1", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-scope",
        ))
        live = self.start(
            generation="g2", transcript_path="/tmp/cursor-scope-live"
        ).lifecycle
        self.prompt("g2")
        self.pre("Read", {"path": "README.md"}, call="t", generation="g2")
        finished = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g2", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
        ))
        self.assertEqual(finished.lifecycle["handle"], live["handle"])
        self.assertFalse(self.store.tool_operation(live["handle"], "t")["active"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g2", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-scope-live",
        ))

        claimed = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-claim-tx"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-claim-tx",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-claim-tx",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-claim-tx",
        ))
        replacement = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-claim-tx-live"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="live",
            attachments=[], transcript_path="/tmp/cursor-claim-tx-live",
        ))
        with mock.patch.object(self.ingress, "settle_turn", return_value=False):
            denied = self.adapter.adapt("preToolUse", self.payload(
                "preToolUse", generation="gen-a", tool_use_id="t",
                tool_name="MCP:claim_ticket", tool_input={"ticket": "KANBAN-2"},
                transcript_path="/tmp/cursor-claim-tx-live",
            ))
        self.assertEqual(denied.output["permission"], "deny")
        self.assertEqual(self.store.get_execution(claimed["handle"]).state, "ended")
        self.assertIsNone(self.store.tool_operation(replacement["handle"], "t"))

    def test_round_ten_receipts_claims_and_resumes_keep_the_owning_run(self):
        first = self.start(generation="gen-a").lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/conversation",
        ))
        replacement = self.start(
            generation="gen-a", transcript_path="/tmp/conversation"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="again",
            attachments=[], transcript_path="/tmp/conversation",
        ))
        replay = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/conversation",
            kanban_work_handle=replacement["handle"],
        ))
        self.assertEqual(replay.lifecycle["handle"], first["handle"])
        self.assertNotEqual(
            self.store.get_execution(replacement["handle"]).state, "ended"
        )
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/conversation",
            kanban_work_handle=replacement["handle"],
        ))

        ended = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-claim-reuse"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="t1",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-claim-reuse",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="t1",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-claim-reuse",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-claim-reuse",
        ))
        live = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-claim-reuse"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="live",
            attachments=[], transcript_path="/tmp/cursor-claim-reuse",
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-claim-reuse",
            kanban_work_handle=live["handle"],
        ))
        with mock.patch.object(self.ingress, "settle_turn", return_value=False):
            denied = self.adapter.adapt("preToolUse", self.payload(
                "preToolUse", generation="gen-a", tool_use_id="t1",
                tool_name="MCP:claim_ticket", tool_input={"ticket": "KANBAN-2"},
                transcript_path="/tmp/cursor-claim-reuse",
            ))
        self.assertEqual(denied.output["permission"], "deny")
        self.assertEqual(len(self.store.unsettled_stops(live["handle"])), 1)
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-claim-reuse",
            kanban_work_handle=live["handle"],
        ))

        old = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-finish-old"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-finish-old",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-finish-old",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-finish-old",
        ))
        current = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-finish-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="new",
            attachments=[], transcript_path="/tmp/cursor-finish-new",
        ))
        started_tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-finish-new",
        ))
        finished_tool = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-finish-new",
        ))
        self.assertEqual(started_tool.lifecycle["handle"], current["handle"])
        self.assertEqual(finished_tool.lifecycle["handle"], current["handle"])
        self.assertFalse(self.store.tool_operation(current["handle"], "t")["active"])
        self.assertEqual(
            self.adapter.adapt("stop", self.payload(
                "stop", generation="gen-a", status="completed", loop_count=0,
                transcript_path="/tmp/cursor-finish-new",
            )).lifecycle["status"],
            "observed",
        )
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-finish-new",
        ))

        legacy = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-legacy-end"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-legacy-end",
        ))
        legacy_execution = self.store.get_execution(legacy["handle"])
        db = sqlite3.connect(self.store.path)
        db.execute(
            "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
            ("cursor", self.adapter._scoped_terminal_marker(legacy_execution)),
        )
        db.commit()
        db.close()
        upgraded = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-legacy-end"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="upgraded",
            attachments=[], transcript_path="/tmp/cursor-legacy-end",
        ))
        ended_upgrade = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-legacy-end",
            kanban_work_handle=upgraded["handle"],
        ))
        self.assertEqual(ended_upgrade.lifecycle["handle"], upgraded["handle"])
        self.assertEqual(
            self.store.get_execution(upgraded["handle"]).state, "ended"
        )

        previous = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-old-tool"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-old-tool",
        ))
        live_tool_run = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-new-tool"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="tools",
            attachments=[], transcript_path="/tmp/cursor-new-tool",
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-new-tool",
            kanban_work_handle=live_tool_run["handle"],
        ))
        delayed = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="late",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-old-tool",
            kanban_work_handle=live_tool_run["handle"],
        ))
        self.assertNotEqual(delayed.lifecycle["handle"], live_tool_run["handle"])
        self.assertIsNone(self.store.tool_operation(live_tool_run["handle"], "late"))
        delayed_claim = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="late-claim",
            tool_name="MCP:claim_ticket", tool_input={"ticket": "KANBAN-3"},
            transcript_path="/tmp/cursor-old-tool",
            kanban_work_handle=live_tool_run["handle"],
        ))
        self.assertEqual(delayed_claim.output["permission"], "allow")
        self.assertEqual(len(self.store.unsettled_stops(live_tool_run["handle"])), 1)
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=10, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-new-tool",
            kanban_work_handle=live_tool_run["handle"],
        ))

        cli_old = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-cli-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-1", prompt="old",
            attachments=[], transcript_path="/tmp/cursor-cli-old",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=11, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-cli-old",
        ))
        cli_new = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-cli-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-2", prompt="new",
            attachments=[], transcript_path="/tmp/cursor-cli-new",
        ))
        delayed_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-cli-old",
            kanban_work_handle=cli_old["handle"],
        ))
        self.assertEqual(delayed_stop.lifecycle["handle"], cli_old["handle"])
        self.assertEqual(self.store.unsettled_stops(cli_new["handle"]), [])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=12, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-cli-new",
        ))

        bare = self.start(generation="conv-a").lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-bare-1", prompt="bare",
            attachments=[],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=13, is_background_agent=False,
            final_status="completed",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-bare-2", prompt="resume",
            attachments=[],
        ))
        self.assertNotEqual(resumed.lifecycle["handle"], bare["handle"])
        resumed_end = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=14, is_background_agent=False,
            final_status="completed",
        ))
        self.assertEqual(resumed_end.lifecycle["handle"], resumed.lifecycle["handle"])
        self.assertEqual(
            self.store.get_execution(resumed.lifecycle["handle"]).state, "ended"
        )

        parent = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-child"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-child-1", prompt="parent",
            attachments=[], transcript_path="/tmp/cursor-child",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=15, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-child",
        ))
        resumed_parent = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-child-2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-child",
        )).lifecycle
        child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="prompt-child-2", subagent_id="child-1",
            subagent_type="generalPurpose", task="inspect",
            parent_conversation_id="conv-a", tool_call_id="task-1",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child",
        )).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=16, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-child",
        ))
        self.assertEqual(
            self.store.get_execution(resumed_parent["handle"]).state, "ended"
        )
        self.assertEqual(self.store.get_execution(child["handle"]).state, "ended")
        self.assertEqual(self.store.get_execution(parent["handle"]).state, "ended")

        gate = threading.Event()
        entered = threading.Event()

        def slow_derive(checkout):
            entered.set()
            gate.wait(2)
            return None

        start_store = Store(self.state, now=self.clock)
        prompt_store = Store(self.state, now=self.clock)
        start_adapter = CursorAdapter(
            start_store,
            EventIngestor(
                start_store, now=self.clock, synchronous=False,
                derive_repo=slow_derive,
            ),
            now=self.clock,
            instructions_provider=lambda harness: "Kanban workflow",
        )
        prompt_adapter = CursorAdapter(
            prompt_store,
            EventIngestor(
                prompt_store, now=self.clock, synchronous=False,
                derive_repo=lambda checkout: None,
            ),
            now=self.clock,
            instructions_provider=lambda harness: "Kanban workflow",
        )
        results = {}
        errors = {}

        def run_start():
            try:
                results["start"] = start_adapter.adapt(
                    "sessionStart", self.payload(
                        "sessionStart", generation="conv-a",
                        session_id="conv-a", is_background_agent=False,
                        composer_mode="agent",
                    ),
                )
            except Exception as error:
                errors["start"] = error

        def run_prompt():
            entered.wait(2)
            try:
                results["prompt"] = prompt_adapter.adapt(
                    "beforeSubmitPrompt", self.payload(
                        "beforeSubmitPrompt", generation="prompt-race",
                        prompt="race", attachments=[],
                    ),
                )
            except Exception as error:
                errors["prompt"] = error

        starter = threading.Thread(target=run_start)
        prompter = threading.Thread(target=run_prompt)
        starter.start()
        prompter.start()
        time.sleep(0.2)
        gate.set()
        starter.join()
        prompter.join()
        start_store.close()
        prompt_store.close()
        self.assertEqual(errors, {})
        self.assertEqual(
            results["start"].lifecycle["handle"],
            results["prompt"].lifecycle["handle"],
        )
        live_handles = [
            item.handle for item in self.store.executions_for_native(
                "cursor", "conv-a", None
            ) if item.state != "ended"
        ]
        self.assertEqual(live_handles, [results["start"].lifecycle["handle"]])

    def test_round_eleven_hints_starts_and_resumes_keep_the_owning_run(self):
        old = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-stale-claim"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-stale-claim",
        ))
        live = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-live-claim"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="live",
            attachments=[], transcript_path="/tmp/cursor-live-claim",
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-live-claim",
            kanban_work_handle=live["handle"],
        ))
        with mock.patch.object(self.ingress, "settle_turn", return_value=False):
            denied = self.adapter.adapt("preToolUse", self.payload(
                "preToolUse", generation="gen-a", tool_use_id="claim",
                tool_name="MCP:claim_ticket", tool_input={"ticket": "KANBAN-2"},
                transcript_path="/tmp/cursor-live-claim",
                kanban_work_handle=old["handle"],
            ))
        self.assertEqual(denied.output["permission"], "deny")
        self.assertEqual(len(self.store.unsettled_stops(live["handle"])), 1)
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-live-claim",
            kanban_work_handle=live["handle"],
        ))

        ended = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-legacy-old"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-legacy-old",
        ))
        ended_execution = self.store.get_execution(ended["handle"])
        db = sqlite3.connect(self.store.path)
        db.execute(
            "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
            ("cursor", self.adapter._scoped_terminal_marker(ended_execution)),
        )
        db.execute(
            "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
            ("cursor", self.adapter._terminal_receipt_id(
                "conv-a", "sessionEnd", "gen-a",
                ended_execution.run_generation, self.payload(
                    "sessionEnd", generation="gen-a", session_id="conv-a",
                    reason="completed", duration_ms=3,
                    is_background_agent=False, final_status="completed",
                    transcript_path="/tmp/cursor-legacy-old",
                ),
            )),
        )
        db.commit()
        db.close()
        self.assertTrue(self.adapter._legacy_terminal_receipt(
            "conv-a", "gen-a", ended_execution, self.payload(
                "sessionEnd", generation="gen-a", session_id="conv-a",
                reason="completed", duration_ms=3, is_background_agent=False,
                final_status="completed",
                transcript_path="/tmp/cursor-legacy-old",
            ), "sessionEnd",
        ))
        replacement = self.start(
            generation="gen-b", transcript_path="/tmp/cursor-legacy-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-b", prompt="next",
            attachments=[], transcript_path="/tmp/cursor-legacy-new",
        ))
        replay = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-legacy-old",
            kanban_work_handle=replacement["handle"],
        ))
        self.assertEqual(replay.lifecycle["handle"], ended["handle"])
        self.assertNotEqual(
            self.store.get_execution(replacement["handle"]).state, "ended"
        )
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-b", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-legacy-new",
        ))

        previous = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-delay-start"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-delay-start",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-delay-resume", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-delay-resume",
        ))
        with self.assertRaisesRegex(BridgeError, "delayed Cursor prompt"):
            self.start(
                generation="gen-a", transcript_path="/tmp/cursor-delay-start"
            )
        delayed_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-delay-start",
        ))
        self.assertEqual(delayed_stop.lifecycle["handle"], previous["handle"])
        self.assertEqual(
            self.store.unsettled_stops(resumed.lifecycle["handle"]), []
        )
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-delay-resume", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-delay-resume",
        ))

        learned_old = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-learn-old"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-learn-old",
        ))
        learned = self.start(generation="gen-a").lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="learned",
            attachments=[], transcript_path="/tmp/cursor-learn-new",
        ))
        learned_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-learn-old",
        ))
        self.assertEqual(learned_stop.lifecycle["handle"], learned_old["handle"])
        self.assertEqual(self.store.unsettled_stops(learned["handle"]), [])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-learn-new",
        ))

        dummy = self.store.start_execution(
            "codex", "dummy", None, "run-dummy",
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
                (dummy.handle, "run-dummy", "stop", "{}", f"stop-{index}",
                 stamp, stamp),
            )
        db.commit()
        db.close()
        with self.assertRaisesRegex(BridgeError, "lifecycle queue is full"):
            self.start(
                generation="gen-a", transcript_path="/tmp/cursor-register"
            )
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        recovered = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-register"
        ).lifecycle
        self.assertTrue(self.store.has_pending_register(recovered["handle"]))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-register",
        ))

        first = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-inherit"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-inherit-1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-inherit",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=10, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-inherit",
            kanban_work_handle=first["handle"],
        ))
        revived = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-inherit-2",
            prompt="resume", attachments=[],
            transcript_path="/tmp/cursor-inherit",
            kanban_work_handle=first["handle"],
        ))
        self.assertIn("Kanban workflow", revived.output["additional_context"])
        ended_resume = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=11, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-inherit",
            kanban_work_handle=first["handle"],
        ))
        self.assertEqual(
            ended_resume.lifecycle["handle"], revived.lifecycle["handle"]
        )
        self.assertEqual(
            self.store.get_execution(revived.lifecycle["handle"]).state, "ended"
        )

    def test_round_twelve_ambiguous_events_stay_off_the_live_run(self):
        for duration in (1, 2):
            self.start(
                generation="conv-a", transcript_path="/tmp/cursor-cli-old"
            )
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation=f"prompt-old-{duration}",
                prompt="old", attachments=[],
                transcript_path="/tmp/cursor-cli-old",
            ))
            self.adapter.adapt("sessionEnd", self.payload(
                "sessionEnd", generation="conv-a", session_id="conv-a",
                reason="completed", duration_ms=duration,
                is_background_agent=False, final_status="completed",
                transcript_path="/tmp/cursor-cli-old",
            ))
        live = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-cli-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-live", prompt="live",
            attachments=[], transcript_path="/tmp/cursor-cli-new",
        ))
        with self.assertRaisesRegex(BridgeError, "one Cursor generation"):
            self.adapter.adapt("stop", self.payload(
                "stop", generation="conv-a", status="completed", loop_count=0,
                transcript_path="/tmp/cursor-cli-old",
            ))
        self.assertEqual(self.store.unsettled_stops(live["handle"]), [])
        self.assertNotEqual(self.store.get_execution(live["handle"]).state, "ended")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-cli-new",
        ))

        old = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-same"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-same",
        ))
        current = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-same"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="same",
            attachments=[], transcript_path="/tmp/cursor-same",
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-same",
            kanban_work_handle=current["handle"],
        ))
        denied = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="fresh-claim",
            tool_name="MCP:claim_ticket", tool_input={"ticket": "KANBAN-4"},
            transcript_path="/tmp/cursor-same",
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(denied.output["permission"], "deny")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-same",
        ))

        first = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-x"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-x",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1, transcript_path="/tmp/cursor-x",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-x",
        ))
        middle = self.start(
            generation="gen-b", transcript_path="/tmp/cursor-y"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-b", prompt="middle",
            attachments=[], transcript_path="/tmp/cursor-y",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-b", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-y",
        ))
        third = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-y"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="third",
            attachments=[], transcript_path="/tmp/cursor-y",
        ))
        started = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-y",
        ))
        self.assertEqual(started.lifecycle["handle"], third["handle"])
        self.assertTrue(self.store.tool_operation(third["handle"], "t")["active"])
        self.assertEqual(
            self.adapter.adapt("stop", self.payload(
                "stop", generation="gen-a", status="completed", loop_count=0,
                transcript_path="/tmp/cursor-y",
            )).lifecycle["status"],
            "deferred_active_work",
        )
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="t",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1, transcript_path="/tmp/cursor-y",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-y",
        ))

        previous = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-prompt-old"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-prompt-old",
        ))
        replacement = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-prompt-new"
        ).lifecycle
        prompt = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="new",
            attachments=[], transcript_path="/tmp/cursor-prompt-new",
            kanban_work_handle=previous["handle"],
        ))
        self.assertEqual(prompt.lifecycle["handle"], replacement["handle"])
        self.adapter.adapt("preCompact", self.payload(
            "preCompact", generation="gen-a", trigger="auto",
            transcript_path="/tmp/cursor-prompt-new",
        ))
        child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="child-1",
            subagent_type="generalPurpose", task="new",
            parent_conversation_id="conv-a", tool_call_id="task-new",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-prompt-new",
            kanban_work_handle=replacement["handle"],
        ))
        self.assertNotEqual(child.lifecycle["handle"], replacement["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=10, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-prompt-new",
        ))

        cli = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-resume-stop"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-resume-1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-resume-stop",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=11, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-resume-stop",
            kanban_work_handle=cli["handle"],
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-resume-2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-resume-stop",
            kanban_work_handle=cli["handle"],
        ))
        stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-resume-stop",
            kanban_work_handle=cli["handle"],
        ))
        self.assertEqual(stop.lifecycle["handle"], resumed.lifecycle["handle"])
        self.assertEqual(len(self.store.unsettled_stops(resumed.lifecycle["handle"])), 1)

    def test_round_thirteen_expired_receipts_and_resumes_keep_owners(self):
        old = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-expire-old"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-expire-old",
            kanban_work_handle=old["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-expire-old",
            kanban_work_handle=old["handle"],
        ))
        live = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-expire-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="live",
            attachments=[], transcript_path="/tmp/cursor-expire-new",
        ))
        db = sqlite3.connect(self.store.path)
        for event_id in (
            self.adapter._scoped_prompt_event_id(
                "conv-a", "gen-a", old["run_generation"]
            ),
            self.adapter._legacy_prompt_event_id("conv-a", "gen-a"),
        ):
            db.execute(
                "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
                ("cursor", event_id),
            )
        db.commit()
        db.close()
        replay = self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-expire-old",
            kanban_work_handle=old["handle"],
        ))
        self.assertEqual(replay.lifecycle["handle"], old["handle"])
        self.assertEqual(self.store.unsettled_stops(live["handle"]), [])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-expire-new",
        ))

        cli = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-resume-tool"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-tool-1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-resume-tool",
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-resume-tool",
            kanban_work_handle=cli["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-resume-tool",
            kanban_work_handle=cli["handle"],
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="prompt-tool-2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-resume-tool",
            kanban_work_handle=cli["handle"],
        ))
        tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="resume-tool",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-resume-tool",
            kanban_work_handle=cli["handle"],
        ))
        self.assertEqual(tool.lifecycle["handle"], resumed.lifecycle["handle"])
        self.assertTrue(
            self.store.tool_operation(
                resumed.lifecycle["handle"], "resume-tool"
            )["active"]
        )
        deferred = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-resume-tool",
            kanban_work_handle=cli["handle"],
        ))
        self.assertEqual(deferred.lifecycle["status"], "deferred_active_work")
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="resume-tool",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-resume-tool",
        ))
        repeated = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=1,
            transcript_path="/tmp/cursor-resume-tool",
            kanban_work_handle=cli["handle"],
        ))
        self.assertEqual(repeated.lifecycle["handle"], resumed.lifecycle["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-resume-tool",
        ))

        parent = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-child-old"
        ).lifecycle
        self.prompt("gen-a")
        first_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="a",
            subagent_type="generalPurpose", task="old",
            parent_conversation_id="conv-a", tool_call_id="child-old",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-old",
            kanban_work_handle=parent["handle"],
        )).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-child-old",
        ))
        replacement = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-child-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="new",
            attachments=[], transcript_path="/tmp/cursor-child-new",
            kanban_work_handle=replacement["handle"],
        ))
        second_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="a",
            subagent_type="generalPurpose", task="new",
            parent_conversation_id="conv-a", tool_call_id="child-new",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-new",
            kanban_work_handle=replacement["handle"],
        )).lifecycle
        self.assertNotEqual(second_child["handle"], first_child["handle"])
        child_tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="child-tool",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-child-new", subagent_id="a",
        ))
        self.assertEqual(child_tool.lifecycle["handle"], second_child["handle"])
        child_prompt = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="child",
            attachments=[], subagent_id="a",
            transcript_path="/tmp/cursor-child-new",
        ))
        self.assertEqual(child_prompt.lifecycle["handle"], second_child["handle"])
        replay_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="a",
            subagent_type="generalPurpose", task="new",
            parent_conversation_id="conv-a", tool_call_id="child-new",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-new",
            kanban_work_handle=replacement["handle"],
        ))
        self.assertEqual(replay_child.lifecycle["handle"], second_child["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-child-new",
        ))

        ended = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-recover"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-recover",
        ))
        dummy = self.store.start_execution(
            "codex", "dummy-recover", None, "run-dummy",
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
                (dummy.handle, "run-dummy", "stop", "{}", f"recover-{index}",
                 stamp, stamp),
            )
        db.commit()
        db.close()
        with self.assertRaisesRegex(BridgeError, "lifecycle queue is full"):
            self.start(
                generation="gen-a", transcript_path="/tmp/cursor-recover"
            )
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        recovered = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-recover"
        ).lifecycle
        self.assertNotEqual(recovered["handle"], ended["handle"])
        self.assertTrue(self.store.has_pending_register(recovered["handle"]))
        prompt = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="recover",
            attachments=[], transcript_path="/tmp/cursor-recover",
        ))
        self.assertEqual(prompt.lifecycle["handle"], recovered["handle"])

    def test_round_fourteen_delayed_events_and_children_keep_owners(self):
        old = self.start(generation="conv-a").lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p1", prompt="a", attachments=[],
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p1", tool_use_id="resume-call",
            tool_name="Read", tool_input={"path": "README.md"},
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", kanban_work_handle=old["handle"],
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], kanban_work_handle=old["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p2", tool_use_id="resume-call",
            tool_name="Read", tool_input={"path": "README.md"},
            kanban_work_handle=resumed["handle"],
        ))
        delayed = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="p1", tool_use_id="resume-call",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1, kanban_work_handle=old["handle"],
        ))
        self.assertEqual(delayed.lifecycle["handle"], old["handle"])
        self.assertTrue(
            self.store.tool_operation(resumed["handle"], "resume-call")["active"]
        )
        deferred = self.adapter.adapt("stop", self.payload(
            "stop", generation="p2", status="completed", loop_count=0,
            kanban_work_handle=resumed["handle"],
        ))
        self.assertEqual(deferred.lifecycle["status"], "deferred_active_work")
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="p2", tool_use_id="resume-call",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1, kanban_work_handle=resumed["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="p2", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed", kanban_work_handle=resumed["handle"],
        ))

        ended = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-unseen-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-unseen-old",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-unseen-old",
        ))
        live = self.start(
            generation="gen-b", transcript_path="/tmp/cursor-unseen-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-b", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-unseen-new",
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-b", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-unseen-new",
            kanban_work_handle=live["handle"],
        ))
        with self.assertRaisesRegex(BridgeError, "delayed Cursor prompt"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="unseen", prompt="late",
                attachments=[], transcript_path="/tmp/cursor-unseen-old",
                kanban_work_handle=ended["handle"],
            ))
        self.assertEqual(self.store.get_execution(live["handle"]).state, "active")
        self.assertTrue(self.store.unsettled_stops(live["handle"]))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-b", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-unseen-new",
        ))

        expired = self.start(
            generation="g", transcript_path="/tmp/cursor-stop-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a", attachments=[],
            transcript_path="/tmp/cursor-stop-old",
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="g", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-stop-old",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-stop-old",
        ))
        current = self.start(
            generation="g", transcript_path="/tmp/cursor-stop-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="b", attachments=[],
            transcript_path="/tmp/cursor-stop-new",
        ))
        db = sqlite3.connect(self.store.path)
        for event_id in (
            self.adapter._scoped_prompt_event_id(
                "conv-a", "g", expired["run_generation"]
            ),
            self.adapter._legacy_prompt_event_id("conv-a", "g"),
        ):
            db.execute(
                "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
                ("cursor", event_id),
            )
        db.commit()
        db.close()
        replay = self.adapter.adapt("stop", self.payload(
            "stop", generation="g", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-stop-old",
        ))
        self.assertEqual(replay.lifecycle["handle"], expired["handle"])
        self.assertEqual(self.store.unsettled_stops(current["handle"]), [])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-stop-new",
        ))

        parent = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-child-tool-old"
        ).lifecycle
        self.prompt("gen-a")
        first_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="child",
            subagent_type="generalPurpose", task="old",
            parent_conversation_id="conv-a", tool_call_id="child-old",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-tool-old",
            kanban_work_handle=parent["handle"],
        )).lifecycle
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="shared-child",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-child-tool-old", subagent_id="child",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="shared-child",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-child-tool-old", subagent_id="child",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-child-tool-old",
        ))
        replacement = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-child-tool-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="new",
            attachments=[], transcript_path="/tmp/cursor-child-tool-new",
            kanban_work_handle=replacement["handle"],
        ))
        second_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="child",
            subagent_type="generalPurpose", task="new",
            parent_conversation_id="conv-a", tool_call_id="child-new",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-tool-new",
            kanban_work_handle=replacement["handle"],
        )).lifecycle
        child_tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="shared-child",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-child-tool-new", subagent_id="child",
            kanban_work_handle=replacement["handle"],
        ))
        self.assertEqual(child_tool.lifecycle["handle"], second_child["handle"])
        self.assertTrue(
            self.store.tool_operation(second_child["handle"], "shared-child")["active"]
        )
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="gen-a", tool_use_id="shared-child",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-child-tool-new", subagent_id="child",
            kanban_work_handle=replacement["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-child-tool-new",
        ))

        owner = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-child-stop"
        ).lifecycle
        self.prompt("gen-a")
        child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="child",
            subagent_type="generalPurpose", task="inspect",
            parent_conversation_id="conv-a", tool_call_id="child-stop",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-stop",
            kanban_work_handle=owner["handle"],
        )).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="child",
            attachments=[], subagent_id="child",
            transcript_path="/tmp/cursor-child-stop",
        ))
        child_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="gen-a", status="completed", loop_count=0,
            subagent_id="child", transcript_path="/tmp/cursor-child-stop",
        ))
        self.assertEqual(child_stop.lifecycle["handle"], child["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-child-stop",
        ))

        live_parent = self.start(
            generation="g1", transcript_path="/tmp/cursor-child-replay"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="a", attachments=[],
            transcript_path="/tmp/cursor-child-replay",
        ))
        first = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g1", subagent_id="a",
            subagent_type="generalPurpose", task="old",
            parent_conversation_id="conv-a", tool_call_id="replay-old",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-replay",
            kanban_work_handle=live_parent["handle"],
        )).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="child",
            attachments=[], subagent_id="a",
            transcript_path="/tmp/cursor-child-replay",
        ))
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g2", prompt="next", attachments=[],
            transcript_path="/tmp/cursor-child-replay",
        ))
        second = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g2", subagent_id="a",
            subagent_type="generalPurpose", task="new",
            parent_conversation_id="conv-a", tool_call_id="replay-new",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-replay",
            kanban_work_handle=live_parent["handle"],
        )).lifecycle
        self.assertEqual(self.store.get_execution(first["handle"]).state, "ended")
        with self.assertRaisesRegex(BridgeError, "has ended"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="g1", prompt="replay",
                attachments=[], subagent_id="a",
                transcript_path="/tmp/cursor-child-replay",
            ))
        self.assertEqual(self.store.get_execution(second["handle"]).state, "active")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g2", session_id="conv-a",
            reason="completed", duration_ms=10, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-child-replay",
        ))

        prior = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-prompt-recover"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=11, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-prompt-recover",
        ))
        dummy = self.store.start_execution(
            "codex", "dummy-prompt-recover", None, "run-dummy",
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
                 f"prompt-recover-{index}", stamp, stamp),
            )
        db.commit()
        db.close()
        with self.assertRaisesRegex(BridgeError, "lifecycle queue is full"):
            self.start(
                generation="gen-a", transcript_path="/tmp/cursor-prompt-recover"
            )
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        recovered = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="recover",
            attachments=[], transcript_path="/tmp/cursor-prompt-recover",
        )).lifecycle
        self.assertNotEqual(recovered["handle"], prior["handle"])
        retried = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-prompt-recover"
        ).lifecycle
        self.assertEqual(retried["handle"], recovered["handle"])
        tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="gen-a", tool_use_id="recover-tool",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-prompt-recover",
        ))
        self.assertEqual(tool.lifecycle["handle"], recovered["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=12, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-prompt-recover",
        ))

        other = self.root / "other"
        other.mkdir()
        ingress = EventIngestor(
            self.store, self.queue, now=self.clock, synchronous=False,
            derive_repo=lambda checkout: (
                "repo-a" if checkout == str(self.checkout) else "repo-b"
            ),
        )
        first = ingress.ingest_event("cursor", "start", {
            "native_event_id": "reuse-start-1",
            "native_session_id": "conv-reuse",
            "subagent_id": None,
            "checkout": str(self.checkout),
            "lifecycle_capable": True,
        })
        self.store.record_registered(first["handle"], "ws-reuse", "repo-a")
        row = self.store.claim_queue_row(self.clock(), handle=first["handle"])
        if row is not None:
            self.store.finish_queue_row(row, success=True)
        second = ingress.ingest_event("cursor", "start", {
            "native_event_id": "reuse-start-2",
            "native_session_id": "conv-reuse",
            "subagent_id": None,
            "checkout": str(other),
            "lifecycle_capable": False,
        })
        self.assertEqual(second["handle"], first["handle"])
        self.assertFalse(self.store.has_pending_register(first["handle"]))
        self.assertEqual(
            self.store.get_execution(first["handle"]).repo, "repo-a"
        )

    def test_round_fifteen_restarts_and_resumes_keep_fresh_work(self):
        ended = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-learn"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p1", prompt="a", attachments=[],
            transcript_path="/tmp/cursor-learn",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-learn",
        ))
        restarted = self.start(generation="conv-a").lifecycle
        prompt = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="fresh",
            attachments=[], transcript_path="/tmp/cursor-learn",
            kanban_work_handle=restarted["handle"],
        ))
        self.assertEqual(prompt.lifecycle["handle"], restarted["handle"])
        tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="p2", tool_use_id="learn-tool",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-learn",
            kanban_work_handle=restarted["handle"],
        ))
        self.assertEqual(tool.lifecycle["handle"], restarted["handle"])
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="p2", tool_use_id="learn-tool",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-learn",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="p2", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-learn",
        ))

        expired = self.start(
            generation="g", transcript_path="/tmp/cursor-ambient-old"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a", attachments=[],
            transcript_path="/tmp/cursor-ambient-old",
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="g", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-ambient-old",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-ambient-old",
        ))
        live = self.start(
            generation="g", transcript_path="/tmp/cursor-ambient-new"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="b", attachments=[],
            transcript_path="/tmp/cursor-ambient-new",
            kanban_work_handle=live["handle"],
        ))
        db = sqlite3.connect(self.store.path)
        for event_id in (
            self.adapter._scoped_prompt_event_id(
                "conv-a", "g", expired["run_generation"]
            ),
            self.adapter._legacy_prompt_event_id("conv-a", "g"),
        ):
            db.execute(
                "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
                ("cursor", event_id),
            )
        db.commit()
        db.close()
        replay = self.adapter.adapt("stop", self.payload(
            "stop", generation="g", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-ambient-old",
            kanban_work_handle=live["handle"],
        ))
        self.assertEqual(replay.lifecycle["handle"], expired["handle"])
        self.assertEqual(self.store.unsettled_stops(live["handle"]), [])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-ambient-new",
        ))

        previous = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-resume-tool-id"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="resume-p1", prompt="a",
            attachments=[],
            transcript_path="/tmp/cursor-resume-tool-id",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="shared-resume",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-resume-tool-id",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="shared-resume",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-resume-tool-id",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-resume-tool-id",
            kanban_work_handle=previous["handle"],
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="resume-p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-resume-tool-id",
            kanban_work_handle=previous["handle"],
        )).lifecycle
        reused = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="shared-resume",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-resume-tool-id",
            kanban_work_handle=previous["handle"],
        ))
        self.assertEqual(reused.lifecycle["handle"], resumed["handle"])
        self.assertTrue(
            self.store.tool_operation(resumed["handle"], "shared-resume")["active"]
        )
        deferred = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-resume-tool-id",
            kanban_work_handle=previous["handle"],
        ))
        self.assertEqual(deferred.lifecycle["status"], "deferred_active_work")
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="shared-resume",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-resume-tool-id",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-resume-tool-id",
        ))

        prior = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-resume-recover"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="recover-p1", prompt="a",
            attachments=[],
            transcript_path="/tmp/cursor-resume-recover",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-resume-recover",
        ))
        dummy = self.store.start_execution(
            "codex", "dummy-resume-recover", None, "run-dummy",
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
                 f"resume-recover-{index}", stamp, stamp),
            )
        db.commit()
        db.close()
        with self.assertRaisesRegex(BridgeError, "lifecycle queue is full"):
            self.adapter.adapt("beforeSubmitPrompt", self.payload(
                "beforeSubmitPrompt", generation="recover-p2", prompt="resume",
                attachments=[], transcript_path="/tmp/cursor-resume-recover",
                kanban_work_handle=prior["handle"],
            ))
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        recovered = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="recover-p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-resume-recover",
            kanban_work_handle=prior["handle"],
        ))
        self.assertNotEqual(recovered.lifecycle["handle"], prior["handle"])
        self.assertEqual(
            recovered.output["env"]["KANBAN_WORK_HANDLE"],
            recovered.lifecycle["handle"],
        )
        self.assertIn("Kanban workflow", recovered.output["additional_context"])
        cli_tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="cli-recover",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-resume-recover",
        ))
        self.assertEqual(cli_tool.lifecycle["handle"], recovered.lifecycle["handle"])
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="cli-recover",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-resume-recover",
        ))
        ended = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-resume-recover",
        ))
        self.assertEqual(ended.lifecycle["handle"], recovered.lifecycle["handle"])

        owner = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-cli-stops"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="cli-p1", prompt="a",
            attachments=[],
            transcript_path="/tmp/cursor-cli-stops",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-cli-stops",
        ))
        live_resume = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="cli-p2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-cli-stops",
            kanban_work_handle=owner["handle"],
        )).lifecycle
        first_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-cli-stops",
            kanban_work_handle=live_resume["handle"],
        ))
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="cli-p3", prompt="next",
            attachments=[], transcript_path="/tmp/cursor-cli-stops",
            kanban_work_handle=live_resume["handle"],
        ))
        second_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-cli-stops",
            kanban_work_handle=live_resume["handle"],
        ))
        self.assertNotEqual(
            second_stop.lifecycle["operation_id"],
            first_stop.lifecycle["operation_id"],
        )
        self.assertTrue(self.store.unsettled_stops(live_resume["handle"]))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=10, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-cli-stops",
        ))

        parent = self.start(
            generation="g1", transcript_path="/tmp/cursor-child-compact"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="a", attachments=[],
            transcript_path="/tmp/cursor-child-compact",
        ))
        first_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g1", subagent_id="a",
            subagent_type="generalPurpose", task="old",
            parent_conversation_id="conv-a", tool_call_id="compact-old",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-compact",
            kanban_work_handle=parent["handle"],
        )).lifecycle
        self.adapter.adapt("preCompact", self.payload(
            "preCompact", generation="g1", trigger="auto", subagent_id="a",
            transcript_path="/tmp/cursor-child-compact",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g1", session_id="conv-a",
            reason="completed", duration_ms=11, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-child-compact",
        ))
        replacement = self.start(
            generation="g2", transcript_path="/tmp/cursor-child-compact"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g2", prompt="b", attachments=[],
            transcript_path="/tmp/cursor-child-compact",
        ))
        second_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g2", subagent_id="a",
            subagent_type="generalPurpose", task="new",
            parent_conversation_id="conv-a", tool_call_id="compact-new",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-compact",
            kanban_work_handle=replacement["handle"],
        )).lifecycle
        compact = self.adapter.adapt("preCompact", self.payload(
            "preCompact", generation="g1", trigger="auto", subagent_id="a",
            transcript_path="/tmp/cursor-child-compact",
        ))
        self.assertNotEqual(
            (compact.lifecycle or {}).get("handle"), second_child["handle"]
        )
        self.assertEqual(
            self.store.get_execution(first_child["handle"]).state, "ended"
        )

    def test_round_sixteen_delayed_events_keep_replacement_work(self):
        first = self.start(
            generation="g", transcript_path="/tmp/cursor-three-runs"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a", attachments=[],
            transcript_path="/tmp/cursor-three-runs",
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="shared-three",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-three-runs",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="shared-three",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-three-runs",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-three-runs",
        ))
        second = self.start(
            generation="other", transcript_path="/tmp/cursor-three-runs"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="other", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-three-runs",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="other", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-three-runs",
        ))
        third = self.start(
            generation="g", transcript_path="/tmp/cursor-three-runs"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="c", attachments=[],
            transcript_path="/tmp/cursor-three-runs",
            kanban_work_handle=third["handle"],
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="shared-three",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-three-runs",
            kanban_work_handle=third["handle"],
        ))
        delayed = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="shared-three",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-three-runs",
            kanban_work_handle=second["handle"],
        ))
        self.assertEqual(delayed.lifecycle["handle"], first["handle"])
        self.assertTrue(
            self.store.tool_operation(third["handle"], "shared-three")["active"]
        )
        deferred = self.adapter.adapt("stop", self.payload(
            "stop", generation="g", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-three-runs",
            kanban_work_handle=third["handle"],
        ))
        self.assertEqual(deferred.lifecycle["status"], "deferred_active_work")
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="shared-three",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-three-runs",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-three-runs",
        ))

        aged = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-aged-stop"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="aged-p1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-aged-stop",
        ))
        self.clock.advance(days=7, seconds=1)
        self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-aged-stop",
            kanban_work_handle=aged["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-aged-stop",
            kanban_work_handle=aged["handle"],
        ))
        self.store.cleanup(self.clock())
        bare = self.start(generation="conv-a").lifecycle
        replay = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-aged-stop",
            kanban_work_handle=aged["handle"],
        ))
        self.assertEqual(replay.lifecycle["handle"], aged["handle"])
        self.assertEqual(self.store.unsettled_stops(bare["handle"]), [])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed",
        ))

        cli = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-replay-prompt"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="cli-p1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-replay-prompt",
        ))
        first_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-replay-prompt",
        ))
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="cli-p2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-replay-prompt",
        ))
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="cli-p1", prompt="replay",
            attachments=[], transcript_path="/tmp/cursor-replay-prompt",
        ))
        second_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-replay-prompt",
        ))
        self.assertNotEqual(
            second_stop.lifecycle["operation_id"],
            first_stop.lifecycle["operation_id"],
        )
        self.assertTrue(self.store.unsettled_stops(cli["handle"]))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-replay-prompt",
        ))

        ended = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-start-recover"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="recover-p1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-start-recover",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-start-recover",
        ))
        dummy = self.store.start_execution(
            "codex", "dummy-start-recover", None, "run-dummy",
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
                 f"start-recover-{index}", stamp, stamp),
            )
        db.commit()
        db.close()
        with self.assertRaisesRegex(BridgeError, "lifecycle queue is full"):
            self.start(
                generation="conv-a",
                transcript_path="/tmp/cursor-start-recover",
            )
        db = sqlite3.connect(self.store.path)
        db.execute("DELETE FROM queue")
        db.commit()
        db.close()
        recovered = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="recover-p2", prompt="fresh",
            attachments=[], transcript_path="/tmp/cursor-start-recover",
        )).lifecycle
        self.assertNotEqual(recovered["handle"], ended["handle"])
        cli_tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="recover-cli",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-start-recover",
        ))
        self.assertEqual(cli_tool.lifecycle["handle"], recovered["handle"])
        retried = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-start-recover"
        ).lifecycle
        self.assertEqual(retried["handle"], recovered["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-start-recover",
        ))

        prior = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-resume-learn"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="learn-p1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-resume-learn",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=9, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-resume-learn",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="learn-p2", prompt="resume",
            attachments=[], kanban_work_handle=prior["handle"],
        )).lifecycle
        learned = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="learn-resume",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-resume-learn",
            kanban_work_handle=prior["handle"],
        ))
        self.assertEqual(learned.lifecycle["handle"], resumed["handle"])
        follow = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="learn-p3", prompt="next",
            attachments=[], transcript_path="/tmp/cursor-resume-learn",
            kanban_work_handle=prior["handle"],
        ))
        self.assertEqual(follow.lifecycle["handle"], resumed["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=10, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-resume-learn",
        ))

        parent = self.start(
            generation="g", transcript_path="/tmp/cursor-child-a"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a", attachments=[],
            transcript_path="/tmp/cursor-child-a",
        ))
        self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g", subagent_id="child",
            subagent_type="generalPurpose", task="old",
            parent_conversation_id="conv-a", tool_call_id="child-a",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-a",
            kanban_work_handle=parent["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=11, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-child-a",
        ))
        replacement = self.start(
            generation="g", transcript_path="/tmp/cursor-child-b"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="b", attachments=[],
            transcript_path="/tmp/cursor-child-b",
        ))
        live_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="g", subagent_id="child",
            subagent_type="generalPurpose", task="new",
            parent_conversation_id="conv-a", tool_call_id="child-b",
            subagent_model="fixture", is_parallel_worker=False,
            transcript_path="/tmp/cursor-child-b",
            kanban_work_handle=replacement["handle"],
        )).lifecycle
        compact = self.adapter.adapt("preCompact", self.payload(
            "preCompact", generation="g", trigger="auto", subagent_id="child",
            transcript_path="/tmp/cursor-child-a",
            kanban_work_handle=parent["handle"],
        ))
        self.assertNotEqual(
            (compact.lifecycle or {}).get("handle"), live_child["handle"]
        )

    def test_round_seventeen_retention_and_replays_keep_live_work(self):
        aged = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-shared-stop"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="shared-p1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-shared-stop",
        ))
        self.clock.advance(days=7, seconds=-30)
        self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-shared-stop",
            kanban_work_handle=aged["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-shared-stop",
            kanban_work_handle=aged["handle"],
        ))
        live = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-shared-stop"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="shared-p2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-shared-stop",
            kanban_work_handle=live["handle"],
        ))
        self.clock.advance(seconds=60)
        self.store.cleanup(self.clock())
        replay = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-shared-stop",
            kanban_work_handle=aged["handle"],
        ))
        self.assertEqual(replay.lifecycle["handle"], aged["handle"])
        self.assertEqual(self.store.unsettled_stops(live["handle"]), [])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=2, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-shared-stop",
        ))

        first = self.start(
            generation="g", transcript_path="/tmp/cursor-expired-tool"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="a", attachments=[],
            transcript_path="/tmp/cursor-expired-tool",
        ))
        self.clock.advance(days=7, seconds=-30)
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="expired-call",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-expired-tool",
            kanban_work_handle=first["handle"],
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="expired-call",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-expired-tool",
            kanban_work_handle=first["handle"],
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=3, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-expired-tool",
        ))
        second = self.start(
            generation="g", transcript_path="/tmp/cursor-expired-tool"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g", prompt="b", attachments=[],
            transcript_path="/tmp/cursor-expired-tool",
            kanban_work_handle=second["handle"],
        ))
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g", tool_use_id="expired-call",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-expired-tool",
            kanban_work_handle=second["handle"],
        ))
        self.clock.advance(seconds=60)
        self.store.cleanup(self.clock())
        delayed = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="expired-call",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-expired-tool",
            kanban_work_handle=first["handle"],
        ))
        self.assertEqual(delayed.lifecycle["handle"], first["handle"])
        self.assertTrue(
            self.store.tool_operation(second["handle"], "expired-call")["active"]
        )
        deferred = self.adapter.adapt("stop", self.payload(
            "stop", generation="g", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-expired-tool",
            kanban_work_handle=second["handle"],
        ))
        self.assertEqual(deferred.lifecycle["status"], "deferred_active_work")
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g", tool_use_id="expired-call",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-expired-tool",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-expired-tool",
        ))

        started = self.start(
            generation="g1", transcript_path="/tmp/cursor-start-settle"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g1", prompt="a", attachments=[],
            transcript_path="/tmp/cursor-start-settle",
        ))
        self.adapter.adapt("stop", self.payload(
            "stop", generation="g1", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-start-settle",
        ))
        self.start(generation="g2", transcript_path="/tmp/cursor-start-settle")
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="g2", prompt="b", attachments=[],
            transcript_path="/tmp/cursor-start-settle",
        ))
        self.assertEqual(self.store.unsettled_stops(started["handle"]), [])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="g2", session_id="conv-a",
            reason="completed", duration_ms=5, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-start-settle",
        ))

        self.start(
            generation="conv-a", transcript_path="/tmp/cursor-start-retry"
        )
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="retry-p1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-start-retry",
        ))
        self.start(generation="conv-a", transcript_path="/tmp/cursor-start-retry")
        first_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-start-retry",
        ))
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="retry-p2", prompt="b",
            attachments=[], transcript_path="/tmp/cursor-start-retry",
        ))
        self.start(generation="conv-a", transcript_path="/tmp/cursor-start-retry")
        second_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-start-retry",
        ))
        self.assertNotEqual(
            second_stop.lifecycle["operation_id"],
            first_stop.lifecycle["operation_id"],
        )
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-start-retry",
        ))

        prior = self.start(
            generation="conv-a", transcript_path="/tmp/cursor-aged-resume"
        ).lifecycle
        self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="aged-r1", prompt="a",
            attachments=[], transcript_path="/tmp/cursor-aged-resume",
        ))
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=7, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-aged-resume",
        ))
        resumed = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="aged-r2", prompt="resume",
            attachments=[], transcript_path="/tmp/cursor-aged-resume",
            kanban_work_handle=prior["handle"],
        )).lifecycle
        self.clock.advance(days=7, seconds=1)
        self.store.cleanup(self.clock())
        later = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="aged-r3", prompt="later",
            attachments=[], transcript_path="/tmp/cursor-aged-resume",
            kanban_work_handle=resumed["handle"],
        ))
        self.assertEqual(later.lifecycle["handle"], resumed["handle"])
        aged_tool = self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="conv-a", tool_use_id="aged-resume",
            tool_name="Read", tool_input={"path": "README.md"},
            transcript_path="/tmp/cursor-aged-resume",
            kanban_work_handle=resumed["handle"],
        ))
        self.assertEqual(aged_tool.lifecycle["handle"], resumed["handle"])
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="conv-a", tool_use_id="aged-resume",
            tool_name="Read", tool_input={"path": "README.md"},
            tool_output="{}", duration=1,
            transcript_path="/tmp/cursor-aged-resume",
        ))
        aged_stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="conv-a", status="completed", loop_count=0,
            transcript_path="/tmp/cursor-aged-resume",
            kanban_work_handle=resumed["handle"],
        ))
        self.assertEqual(aged_stop.lifecycle["handle"], resumed["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="conv-a", session_id="conv-a",
            reason="completed", duration_ms=8, is_background_agent=False,
            final_status="completed",
            transcript_path="/tmp/cursor-aged-resume",
        ))

    def _end_cursor_run(self, generation, path, duration=1):
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation=generation, session_id="conv-a",
            reason="completed", duration_ms=duration, is_background_agent=False,
            final_status="completed", transcript_path=path,
        ))

    def _start_cursor_child(self, generation, path):
        live = self.start(generation=generation, transcript_path=path).lifecycle
        self.prompt(generation)
        return self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation=generation, subagent_id="child",
            subagent_type="generalPurpose", task="y",
            parent_conversation_id="conv-a", tool_call_id="c2",
            subagent_model="m", is_parallel_worker=False,
            transcript_path=path, kanban_work_handle=live["handle"],
        )).lifecycle["handle"]

    def test_inherited_handle_cannot_hide_a_restarted_child_call(self):
        self._start_cursor_child("g1", "/old")
        old = self.store.current_execution("cursor", "conv-a", None)
        call = dict(tool_use_id="t", tool_name="Read", tool_input={},
                    subagent_id="child", kanban_work_handle=old.handle)
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g1", **call,
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g1", **call, tool_output="{}", duration=1,
        ))
        self._end_cursor_run("g1", "/old")
        child = self._start_cursor_child("g2", "/new")
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", generation="g2", transcript_path="/new", **call,
        ))
        self.assertTrue(self.store.tool_operation(child, "t")["active"])
        # The completion can omit the path and reuse the ended child's tool ID.
        finished = self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", generation="g2", **call, tool_output="{}", duration=1,
        ))
        self.assertEqual(finished.lifecycle["handle"], child)
        self.assertFalse(self.store.tool_operation(child, "t")["active"])

    def test_transcript_shared_by_ended_parents_cannot_close_a_live_child_call(self):
        for duration in (1, 2):
            self.start(generation="g", transcript_path="/old")
            self._end_cursor_run("g", "/old", duration)
        child = self._start_cursor_child("g", "/new")
        call = dict(generation="g", tool_use_id="t", tool_name="Read",
                    tool_input={}, subagent_id="child")
        self.adapter.adapt("preToolUse", self.payload(
            "preToolUse", **call, transcript_path="/new",
        ))
        self.adapter.adapt("postToolUse", self.payload(
            "postToolUse", **call, transcript_path="/old", tool_output="{}", duration=1,
        ))
        self.assertTrue(self.store.tool_operation(child, "t")["active"])

    def test_expired_tool_start_replay_cannot_block_stop_or_bypass_claim_gate(self):
        old = self.start(generation="g", transcript_path="/shared").lifecycle
        self.prompt("g")
        calls = [
            dict(generation="g", transcript_path="/shared", tool_use_id=tool,
                 tool_name=tool, tool_input={})
            for tool in ("Read", "MCP:claim_ticket")
        ]
        for call in calls:
            self.adapter.adapt("preToolUse", self.payload("preToolUse", **call))
            self.adapter.adapt("postToolUse", self.payload(
                "postToolUse", **call, tool_output="{}", duration=1,
            ))
        self.clock.advance(days=6, hours=23)
        self._end_cursor_run("g", "/shared")
        self.clock.advance(hours=2)
        self.store.cleanup(self.clock())
        live = self.start(generation="g", transcript_path="/shared").lifecycle
        self.prompt("g")
        replay = self.adapter.adapt("preToolUse", self.payload("preToolUse", **calls[0]))
        self.assertEqual(replay.lifecycle["handle"], old["handle"])
        self.assertIsNone(self.store.tool_operation(live["handle"], "Read"))
        stop = self.adapter.adapt("stop", self.payload(
            "stop", generation="g", status="completed", loop_count=0,
            transcript_path="/shared",
        ))
        self.assertEqual(stop.lifecycle["handle"], live["handle"])
        self.assertIn("operation_id", stop.lifecycle)
        claim = self.adapter.adapt("preToolUse", self.payload("preToolUse", **calls[1]))
        self.assertEqual(claim.output["permission"], "deny")
        self.assertTrue(self.store.unsettled_stops(live["handle"]))

    def test_retry_after_resume_mint_restores_the_environment_and_instructions(self):
        old = self.start(generation="g", transcript_path="/shared").lifecycle
        self._end_cursor_run("g", "/shared")
        prompt = self.payload(
            "beforeSubmitPrompt", generation="p2", prompt="resume",
            attachments=[], transcript_path="/shared", kanban_work_handle=old["handle"],
        )
        resumed = self.adapter._resume_from_prompt("conv-a", "p2", prompt)
        retry = self.adapter.adapt("beforeSubmitPrompt", prompt)
        self.assertEqual(retry.output["env"]["KANBAN_WORK_HANDLE"], resumed.handle)
        self.assertIn("Kanban workflow", retry.output["additional_context"])
        self.assertEqual(self.adapter.adapt("beforeSubmitPrompt", prompt).output, retry.output)
        self.assertNotIn("env", self.prompt("p3").output)

    def test_long_conversations_do_not_trigger_quadratic_tool_hook_queries(self):
        for index in range(40):
            self.start(generation=f"g{index}", transcript_path="/shared")
            self._end_cursor_run(f"g{index}", "/shared", index + 1)
        self.start(generation="no-path")
        self._end_cursor_run("no-path", None, 41)

        def bounded_hook(event, **fields):
            # Real hooks open a fresh adapter without a cached start chain.
            fresh = CursorAdapter(self.store, self.ingress, now=self.clock)
            statements = []
            self.store._connection.set_trace_callback(statements.append)
            try:
                result = fresh.adapt(event, self.payload(
                    event, transcript_path="/shared", **fields,
                ))
            finally:
                self.store._connection.set_trace_callback(None)
            self.assertLess(len(statements), 500, event)
            return result.lifecycle["handle"]

        live = bounded_hook("sessionStart", generation="g40", session_id="conv-a",
                            is_background_agent=False, composer_mode="agent")
        self.assertEqual(bounded_hook("beforeSubmitPrompt", generation="new-prompt",
                                      prompt="now", attachments=[]), live)
        self.assertEqual(bounded_hook("preToolUse", generation="g40", tool_use_id="t",
                                      tool_name="Read", tool_input={},
                                      kanban_work_handle=live), live)

    def test_child_prompt_keeps_the_child_handle(self):
        parent = self.start().lifecycle
        self.prompt("gen-a")
        child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="child-1",
            subagent_type="generalPurpose", task="inspect",
            parent_conversation_id="conv-a", tool_call_id="task-1",
            subagent_model="fixture", is_parallel_worker=False,
        )).lifecycle
        prompt = self.adapter.adapt("beforeSubmitPrompt", self.payload(
            "beforeSubmitPrompt", generation="gen-a", prompt="child",
            attachments=[], subagent_id="child-1",
        ))
        self.assertEqual(prompt.lifecycle["handle"], child["handle"])
        self.assertEqual(
            prompt.output["additional_context"],
            f"Kanban work handle: {child['handle']}",
        )
        self.assertNotEqual(child["handle"], parent["handle"])

    def test_prompt_after_session_end_does_not_emit_the_ended_handle(self):
        started = self.start().lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
        ))
        with self.assertRaisesRegex(BridgeError, "delayed Cursor prompt"):
            self.prompt("gen-a")
        self.assertEqual(self.store.get_execution(started["handle"]).state, "ended")

    def test_live_handle_recovers_when_restart_left_tools_on_the_ended_receipt(self):
        # Failure: a restart that minted the new handle and then failed to
        # record its prompt receipt left later tools on the ended handle.
        old = self.start(transcript_path="/tmp/cursor-old").lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
        ))
        minted = self.ingress.ingest_event("cursor", "start", {
            "native_event_id": "broken-restart",
            "native_session_id": "conv-a",
            "subagent_id": None,
            "checkout": str(self.checkout),
            "lifecycle_capable": True,
        })
        prompt = self.prompt("gen-a")
        self.assertEqual(prompt.lifecycle["handle"], minted["handle"])
        tool = self.pre(
            "Read", {"path": "README.md"}, call="recover", generation="gen-a"
        )
        self.assertEqual(tool.lifecycle["handle"], minted["handle"])
        self.assertNotEqual(minted["handle"], old["handle"])

    def test_pre_upgrade_live_session_still_correlates_unscoped_receipts(self):
        started = self.start(generation="gen-live").lifecycle
        execution = self.store.get_execution(started["handle"])
        self.adapter._record(
            "cursor", "activity", execution,
            self.adapter._legacy_prompt_event_id("conv-a", "gen-legacy"),
        )
        tool = self.pre(
            "Read", {"path": "README.md"}, call="legacy", generation="gen-legacy"
        )
        self.assertEqual(tool.lifecycle["handle"], started["handle"])
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-live", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
        ))

        old = self.start(
            generation="gen-a", transcript_path="/tmp/cursor-old"
        ).lifecycle
        self.prompt("gen-a")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/cursor-old",
        ))
        new = self.start(
            generation="gen-b", transcript_path="/tmp/cursor-new"
        ).lifecycle
        self.prompt("gen-b")
        db = sqlite3.connect(self.store.path)
        for generation, execution in (
            ("gen-a", old), ("gen-b", new),
        ):
            db.execute(
                "DELETE FROM native_events WHERE harness=? AND native_event_id=?",
                ("cursor", self.adapter._scoped_prompt_event_id(
                    "conv-a", generation, execution["run_generation"]
                )),
            )
            db.execute(
                "INSERT OR REPLACE INTO native_events("
                "harness,native_event_id,event_name,handle,run_generation,"
                "state,result,created_at,completed_at) VALUES(?,?,?,?,?,?,?,?,?)",
                (
                    "cursor",
                    self.adapter._legacy_prompt_event_id("conv-a", generation),
                    "activity", execution["handle"], execution["run_generation"],
                    "done",
                    json.dumps({
                        "status": "observed", "handle": execution["handle"],
                        "run_generation": execution["run_generation"],
                    }),
                    "2026-09-12T12:00:00+00:00", "2026-09-12T12:00:00+00:00",
                ),
            )
        db.commit()
        db.close()
        delayed = self.pre(
            "Read", {"path": "README.md"}, call="upgrade-late", generation="gen-a"
        )
        self.assertEqual(delayed.lifecycle["handle"], old["handle"])
        self.assertEqual(delayed.lifecycle["status"], "dropped_ended_generation")
        self.assertNotEqual(self.store.get_execution(new["handle"]).state, "ended")

    def test_late_old_session_end_cannot_retarget_new_generation(self):
        old = self.start().lifecycle
        self.prompt("gen-a")
        old_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="child-old",
            subagent_type="generalPurpose", task="old work",
            parent_conversation_id="conv-a", tool_call_id="task-old",
            subagent_model="fixture", is_parallel_worker=False,
        )).lifecycle
        self.adapter._record(
            "cursor", "end", self.store.get_execution(old["handle"]), "end-old"
        )
        new = self.adapter.adapt("sessionStart", self.payload(
            "sessionStart", generation="gen-new", session_id="conv-a",
            is_background_agent=False, composer_mode="agent",
            transcript_path="/tmp/new-generation",
        )).lifecycle
        self.prompt("gen-new")
        new_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-new", subagent_id="child-new",
            subagent_type="generalPurpose", task="new work",
            parent_conversation_id="conv-a", tool_call_id="task-new",
            subagent_model="fixture", is_parallel_worker=False,
        )).lifecycle

        result = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=1, is_background_agent=False,
            final_status="completed",
        ))
        self.assertEqual(result.lifecycle["status"], "dropped_old_generation")
        self.assertEqual(result.lifecycle["handle"], old["handle"])
        self.assertEqual(self.store.get_execution(old_child["handle"]).state, "ended")
        self.assertNotEqual(self.store.get_execution(new_child["handle"]).state, "ended")
        self.assertNotEqual(self.store.get_execution(new["handle"]).state, "ended")
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-new", session_id="conv-a",
            reason="completed", duration_ms=6, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/new-generation",
        ))

        reused_old = self.start(
            generation="gen-a", transcript_path="/tmp/reuse-old"
        ).lifecycle
        self.prompt("gen-a")
        reused_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="child-x",
            subagent_type="generalPurpose", task="old",
            parent_conversation_id="conv-a", tool_call_id="task-reuse-old",
            subagent_model="fixture", is_parallel_worker=False,
        )).lifecycle
        self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/reuse-old",
        ))
        reused_new = self.start(
            generation="gen-a", transcript_path="/tmp/reuse-new"
        ).lifecycle
        self.prompt("gen-a")
        with self.assertRaisesRegex(BridgeError, "active parent generation"):
            self.adapter.adapt("subagentStart", self.payload(
                "subagentStart", generation="gen-a", subagent_id="child-x",
                subagent_type="generalPurpose", task="old",
                parent_conversation_id="conv-a", tool_call_id="task-reuse-old",
                subagent_model="fixture", is_parallel_worker=False,
            ))
        live_child = self.adapter.adapt("subagentStart", self.payload(
            "subagentStart", generation="gen-a", subagent_id="child-y",
            subagent_type="generalPurpose", task="new",
            parent_conversation_id="conv-a", tool_call_id="task-reuse-new",
            subagent_model="fixture", is_parallel_worker=False,
        )).lifecycle
        replay = self.adapter.adapt("sessionEnd", self.payload(
            "sessionEnd", generation="gen-a", session_id="conv-a",
            reason="completed", duration_ms=4, is_background_agent=False,
            final_status="completed", transcript_path="/tmp/reuse-old",
        ))
        self.assertEqual(replay.lifecycle["handle"], reused_old["handle"])
        self.assertEqual(self.store.get_execution(reused_child["handle"]).state, "ended")
        self.assertNotEqual(self.store.get_execution(live_child["handle"]).state, "ended")
        self.assertNotEqual(self.store.get_execution(reused_new["handle"]).state, "ended")

    def test_kanban_post_command_is_not_rewritten(self):
        self.start()
        self.prompt()
        result = self.pre("Shell", {"command": "kanban-post --done KANBAN-2 --evidence ok"}, call="post")
        self.assertEqual(result.output, {"permission": "allow"})

    def test_cursor_leaves_ordinary_legacy_commands_available(self):
        self.start()
        commands = [
            'kanban-post "follow-up" --repo aiCodingBaseSetup',
            "kanban-post --comment AICODINGBASESETUP-2 progress",
            "kanban-post --list-tickets",
            "kanban-post --selftest",
        ]
        for index, command in enumerate(commands):
            with self.subTest(command=command):
                result = self.pre("Shell", {"command": command}, call=f"ordinary-{index}")
                self.assertEqual(result.output["permission"], "allow")


class OpenCodeAdapterTests(unittest.TestCase):
    VERSION = "1.18.30"
    INSTANCE = "plugin-instance-a"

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
        self.adapter = OpenCodeAdapter(self.store, self.ingress, now=self.clock)

    def tearDown(self):
        self.store.close()
        self.env.stop()
        self.temp.cleanup()

    def info(self, session="ses-parent", *, parent=None):
        value = {
            "id": session,
            "slug": session,
            "projectID": "global",
            "directory": str(self.checkout),
            "title": session,
            "version": self.VERSION,
            "time": {"created": 1, "updated": 1},
        }
        if parent is not None:
            value["parentID"] = parent
        return value

    def created(self, session="ses-parent", *, parent=None, event="evt-created",
                instance=None):
        return self.adapter.adapt("session.created", {
            "eventID": event,
            "sessionID": session,
            "info": self.info(session, parent=parent),
            "instanceID": instance or self.INSTANCE,
            "clientVersion": self.VERSION,
            "directory": str(self.checkout),
        })

    def before(self, tool, args, *, session="ses-parent", call="call-7", instance=None):
        return self.adapter.adapt("tool.execute.before", {
            "tool": tool,
            "sessionID": session,
            "callID": call,
            "args": args,
            "instanceID": instance or self.INSTANCE,
            "clientVersion": self.VERSION,
            "directory": str(self.checkout),
        })

    def test_created_uses_process_version_and_native_parent_child_identity(self):
        parent = self.created().lifecycle
        child = self.created("ses-child", parent="ses-parent", event="evt-child").lifecycle
        parent_execution = self.store.get_execution(parent["handle"])
        child_execution = self.store.get_execution(child["handle"])
        self.assertEqual(parent_execution.native_session_id, "ses-parent")
        self.assertIsNone(parent_execution.subagent_id)
        self.assertTrue(parent_execution.lifecycle_capable)
        self.assertEqual(child_execution.native_session_id, "ses-parent")
        self.assertEqual(child_execution.subagent_id, "ses-child")
        self.assertTrue(child_execution.lifecycle_capable)

        unlisted = self.adapter.adapt("session.created", {
            "eventID": "evt-unlisted", "sessionID": "ses-unlisted",
            "info": self.info("ses-unlisted"), "clientVersion": "1.18.31",
            "instanceID": self.INSTANCE, "directory": str(self.checkout),
        })
        self.assertTrue(
            self.store.get_execution(unlisted.lifecycle["handle"]).lifecycle_capable
        )
        missing = self.adapter.adapt("session.created", {
            "eventID": "evt-missing-version", "sessionID": "ses-missing-version",
            "info": self.info("ses-missing-version"), "clientVersion": None,
            "instanceID": self.INSTANCE, "directory": str(self.checkout),
        })
        self.assertTrue(
            self.store.get_execution(missing.lifecycle["handle"]).lifecycle_capable
        )

    def test_compaction_preserves_generation_and_parent_idle_defers_for_child(self):
        parent = self.created().lifecycle
        child = self.created("ses-child", parent="ses-parent", event="evt-child").lifecycle
        compacted = self.adapter.adapt("session.compacted", {
            "eventID": "evt-compact", "sessionID": "ses-parent",
            "instanceID": self.INSTANCE, "clientVersion": self.VERSION,
            "directory": str(self.checkout),
        })
        self.assertEqual(compacted.lifecycle["run_generation"], parent["run_generation"])
        idle = self.adapter.adapt("session.idle", {
            "eventID": "evt-idle", "sessionID": "ses-parent",
            "instanceID": self.INSTANCE, "clientVersion": self.VERSION,
            "directory": str(self.checkout),
        })
        self.assertEqual(idle.lifecycle["status"], "deferred_active_work")
        self.assertNotEqual(self.store.get_execution(parent["handle"]).state, "ended")
        self.assertNotEqual(self.store.get_execution(child["handle"]).state, "ended")

    def test_claim_tool_is_denied_only_while_an_earlier_stop_is_unsettled(self):
        handle = self.created().lifecycle["handle"]
        with mock.patch.object(self.ingress, "settle_turn", return_value=False) as settle:
            with self.assertRaisesRegex(BridgeError, re.escape(UNSETTLED_STOP)):
                self.before("kanban_claim_ticket", {"ticket": "KANBAN-2"}, call="claim-0")
        settle.assert_called_once_with(handle)
        self.assertIsNone(self.store.tool_operation(handle, "claim-0"))

        with mock.patch.object(self.ingress, "settle_turn", return_value=True) as settle:
            allowed = self.before("kanban_claim_ticket", {"ticket": "KANBAN-2"}, call="claim-1")
        self.assertEqual(allowed.output, {})
        settle.assert_called_once_with(handle)
        self.assertTrue(self.store.tool_operation(handle, "claim-1")["active"])

    def test_other_kanban_and_unrelated_tools_are_allowed_without_settling(self):
        handle = self.created().lifecycle["handle"]
        cases = [
            ("kanban_complete_ticket", {"handle": "not-a-uuid"}),
            ("kanban_release_ticket", None),
            ("kanban_github_search", {"query": "OpenCode hooks"}),
        ]
        with mock.patch.object(self.ingress, "settle_turn", return_value=False) as settle:
            for index, (tool, args) in enumerate(cases):
                with self.subTest(tool=tool):
                    result = self.before(tool, args, call=f"other-{index}")
                    self.assertEqual(result.output, {})
                    self.assertTrue(
                        self.store.tool_operation(handle, f"other-{index}")["active"]
                    )
        settle.assert_not_called()

    def test_uncorrelatable_calls_are_allowed_and_reads_remain_available(self):
        self.created()
        with mock.patch.object(self.ingress, "settle_turn", return_value=False) as settle:
            claim = self.adapter.adapt("tool.execute.before", {
                "tool": "kanban_claim_ticket", "args": {"ticket": "KANBAN-2"},
                "instanceID": self.INSTANCE, "clientVersion": self.VERSION,
                "directory": str(self.checkout),
            })
            read = self.adapter.adapt("tool.execute.before", {
                "tool": "kanban_list_tickets", "args": {},
                "instanceID": self.INSTANCE, "clientVersion": self.VERSION,
                "directory": str(self.checkout),
            })
        self.assertEqual(claim.output, {})
        self.assertIsNone(claim.lifecycle)
        self.assertEqual(read.output, {})
        settle.assert_not_called()

    def test_success_after_closes_only_its_journaled_original_call(self):
        parent = self.created().lifecycle
        self.before("read", {"filePath": "README.md"}, call="call-ok")
        result = self.adapter.adapt("tool.execute.after", {
            "tool": "read", "sessionID": "ses-parent", "callID": "call-ok",
            "instanceID": self.INSTANCE,
        })
        self.assertEqual(result.lifecycle["handle"], parent["handle"])
        self.assertFalse(self.store.tool_operation(parent["handle"], "call-ok")["active"])
        with self.assertRaisesRegex(BridgeError, "cannot correlate"):
            self.adapter.adapt("tool.execute.after", {
                "tool": "bash", "sessionID": "ses-parent", "callID": "call-ok",
                "instanceID": self.INSTANCE,
            })

    def test_failed_tool_without_after_remains_active_and_idle_does_not_invent_failure(self):
        parent = self.created().lifecycle
        self.before("read", {"filePath": "missing"}, call="failed-call")
        idle = self.adapter.adapt("session.idle", {
            "eventID": "evt-idle-failed", "sessionID": "ses-parent",
            "instanceID": self.INSTANCE, "clientVersion": self.VERSION,
            "directory": str(self.checkout),
        })
        self.assertEqual(idle.lifecycle["status"], "deferred_active_work")
        self.assertTrue(self.store.tool_operation(parent["handle"], "failed-call")["active"])
        missing = self.adapter.adapt("session.error", {
            "eventID": "evt-error", "error": {
                "name": "UnknownError", "data": {"message": "boom"},
            }, "instanceID": self.INSTANCE, "clientVersion": self.VERSION,
            "directory": str(self.checkout),
        })
        self.assertEqual(missing.lifecycle["status"], "ignored_missing_identity")

    def test_first_observation_is_journaled_capable_and_kept_by_later_create(self):
        observed = self.adapter.adapt("system.transform", {
            "sessionID": "ses-resumed", "clientVersion": self.VERSION,
            "instanceID": self.INSTANCE, "directory": str(self.checkout),
        })
        execution = self.store.get_execution(observed.lifecycle["handle"])
        self.assertTrue(execution.lifecycle_capable)
        claim = self.adapter.adapt("tool.execute.before", {
            "tool": "kanban_claim_ticket", "sessionID": "ses-resumed",
            "callID": "resumed-call", "args": {"ticket": "KANBAN-2"},
            "instanceID": self.INSTANCE, "clientVersion": self.VERSION,
            "directory": str(self.checkout),
        })
        self.assertEqual(claim.output, {})
        self.assertEqual(claim.lifecycle["handle"], execution.handle)
        later_created = self.created("ses-resumed", event="evt-created-late")
        self.assertEqual(later_created.lifecycle["handle"], execution.handle)
        self.assertTrue(self.store.get_execution(execution.handle).lifecycle_capable)

    def test_deleted_ends_exact_children_before_parent_without_latest_lookup(self):
        parent = self.created().lifecycle
        child = self.created("ses-child", parent="ses-parent", event="evt-child").lifecycle
        deleted = self.adapter.adapt("session.deleted", {
            "eventID": "evt-delete-parent", "sessionID": "ses-parent",
            "info": self.info(), "clientVersion": self.VERSION,
            "instanceID": self.INSTANCE, "directory": str(self.checkout),
        })
        self.assertEqual(deleted.lifecycle["handle"], parent["handle"])
        self.assertEqual(self.store.get_execution(child["handle"]).state, "ended")
        self.assertEqual(self.store.get_execution(parent["handle"]).state, "ended")

    def test_system_transform_returns_only_current_handle(self):
        started = self.created().lifecycle
        transformed = self.adapter.adapt("system.transform", {
            "sessionID": "ses-parent", "clientVersion": self.VERSION,
            "instanceID": self.INSTANCE, "directory": str(self.checkout),
        })
        self.assertEqual(transformed.output, {"handle": started["handle"]})

    def test_system_transform_settles_the_previous_turn(self):
        handle = self.created().lifecycle["handle"]
        self.adapter.adapt("session.idle", {
            "eventID": "evt-idle-settle", "sessionID": "ses-parent",
            "instanceID": self.INSTANCE, "clientVersion": self.VERSION,
            "directory": str(self.checkout),
        })
        self.assertEqual(len(self.store.unsettled_stops(handle)), 1)
        with mock.patch.object(
            self.ingress, "settle_turn", wraps=self.ingress.settle_turn
        ) as settle:
            self.adapter.adapt("system.transform", {
                "sessionID": "ses-parent", "clientVersion": self.VERSION,
                "instanceID": self.INSTANCE, "directory": str(self.checkout),
            })
        settle.assert_called_once_with(handle)
        self.assertEqual(self.store.unsettled_stops(handle), [])

    def test_kanban_post_command_is_not_rewritten(self):
        self.created()
        native = {"command": "kanban-post --done KANBAN-2 --evidence ok"}
        result = self.before("bash", native, call="post")
        self.assertNotIn("args", result.output)

    def test_opencode_leaves_ordinary_legacy_commands_available(self):
        self.created()
        commands = [
            'kanban-post "follow-up" --repo aiCodingBaseSetup',
            "kanban-post --comment AICODINGBASESETUP-2 progress",
            "kanban-post --list-tickets",
            "kanban-post --selftest",
        ]
        for index, command in enumerate(commands):
            with self.subTest(command=command):
                result = self.before("bash", {"command": command}, call=f"ordinary-{index}")
                self.assertEqual(result.output, {})

    def test_new_plugin_instance_mints_fresh_generation_and_late_old_event_stays_old(self):
        old_instance = "plugin-instance-old"
        new_instance = "plugin-instance-new"
        old = self.created(instance=old_instance).lifecycle
        self.before("read", {"filePath": "old"}, call="old-call", instance=old_instance)

        self.store.close()
        self.store = Store(self.state, now=self.clock)
        self.queue = LifecycleQueue(self.store, now=self.clock)
        self.ingress = EventIngestor(
            self.store, self.queue, now=self.clock, synchronous=False,
            derive_repo=lambda checkout: None,
        )
        self.adapter = OpenCodeAdapter(self.store, self.ingress, now=self.clock)

        observed = self.adapter.adapt("system.transform", {
            "sessionID": "ses-parent", "instanceID": new_instance,
            "clientVersion": self.VERSION, "directory": str(self.checkout),
        })
        current = self.store.get_execution(observed.lifecycle["handle"])
        self.assertNotEqual(current.handle, old["handle"])
        self.assertNotEqual(current.run_generation, old["run_generation"])
        self.assertTrue(current.lifecycle_capable)

        new_tool = self.adapter.adapt("tool.execute.before", {
            "tool": "read", "sessionID": "ses-parent", "callID": "new-call",
            "args": {"filePath": "new"}, "instanceID": new_instance,
            "clientVersion": self.VERSION, "directory": str(self.checkout),
        })
        self.assertEqual(new_tool.lifecycle["handle"], current.handle)
        idle = self.adapter.adapt("session.idle", {
            "eventID": "evt-new-idle", "sessionID": "ses-parent",
            "instanceID": new_instance, "clientVersion": self.VERSION,
            "directory": str(self.checkout),
        })
        self.assertEqual(idle.lifecycle["status"], "deferred_active_work")

        late = self.adapter.adapt("tool.execute.after", {
            "tool": "read", "sessionID": "ses-parent", "callID": "old-call",
            "instanceID": old_instance,
        })
        self.assertEqual(late.lifecycle["handle"], old["handle"])
        self.assertFalse(self.store.tool_operation(old["handle"], "old-call")["active"])
        self.assertTrue(self.store.tool_operation(current.handle, "new-call")["active"])

        later_created = self.created(instance=new_instance, event="evt-created-new-instance")
        self.assertEqual(later_created.lifecycle["handle"], current.handle)
        self.assertTrue(self.store.get_execution(current.handle).lifecycle_capable)

    def test_tool_and_idle_each_mint_fresh_generation_when_first_seen_by_new_plugin_instance(self):
        old_instance = "plugin-instance-old"
        old_tool = self.created("ses-tool", event="evt-old-tool",
                                instance=old_instance).lifecycle
        old_idle = self.created("ses-idle", event="evt-old-idle",
                                instance=old_instance).lifecycle

        self.store.close()
        self.store = Store(self.state, now=self.clock)
        self.queue = LifecycleQueue(self.store, now=self.clock)
        self.ingress = EventIngestor(
            self.store, self.queue, now=self.clock, synchronous=False,
            derive_repo=lambda checkout: None,
        )
        self.adapter = OpenCodeAdapter(self.store, self.ingress, now=self.clock)

        tool = self.adapter.adapt("tool.execute.before", {
            "tool": "read", "sessionID": "ses-tool", "callID": "new-tool",
            "args": {"filePath": "README.md"}, "instanceID": "plugin-tool-new",
            "clientVersion": self.VERSION, "directory": str(self.checkout),
        })
        tool_execution = self.store.get_execution(tool.lifecycle["handle"])
        self.assertNotEqual(tool_execution.handle, old_tool["handle"])
        self.assertTrue(tool_execution.lifecycle_capable)

        idle = self.adapter.adapt("session.idle", {
            "eventID": "evt-first-idle", "sessionID": "ses-idle",
            "instanceID": "plugin-idle-new", "clientVersion": self.VERSION,
            "directory": str(self.checkout),
        })
        idle_execution = self.store.get_execution(idle.lifecycle["handle"])
        self.assertNotEqual(idle_execution.handle, old_idle["handle"])
        self.assertTrue(idle_execution.lifecycle_capable)


class AntigravityAdapterTests(unittest.TestCase):
    """Replays hook payloads captured from agy 1.5.20 on 2026-11-30."""

    FIXTURE = Path(__file__).resolve().parents[1] / "fixtures" / "antigravity" / "kanban-hooks.jsonl"
    BACKGROUND, PARENT, CHILD = "ca43a6bb", "f63a6e3c", "e64825c0"
    DIRECT_MCP = "7acd3737"

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.env = mock.patch.dict(os.environ, {
            "KANBAN_URL": "http://127.0.0.1:8765",
            "KANBAN_TEST_TOKEN": "fixture-only-token",
            "AICODINGSETUP_SKIP_NETWORK": "1",
        }, clear=False)
        self.env.start()
        self.clock = Clock()
        self.store = Store(Path(self.temp.name) / "state" / "kanban-work.sqlite3", now=self.clock)
        self.queue = LifecycleQueue(self.store, now=self.clock)
        self.ingress = EventIngestor(
            self.store, self.queue, now=self.clock, synchronous=False,
            derive_repo=lambda checkout: None,
        )
        self.adapter = AntigravityAdapter(
            self.store, self.ingress, now=self.clock,
            instructions_provider=lambda harness: "Kanban workflow",
        )
        self.events = [json.loads(line) for line in self.FIXTURE.read_text().splitlines()]

    def tearDown(self):
        self.store.close()
        self.env.stop()
        self.temp.cleanup()

    def captured(self, event, conversation, index=0):
        return [p for p in self.events if p["hookEventName"] == event
                and p["conversationId"].startswith(conversation)][index]

    def send(self, payload):
        self.clock.advance(seconds=1)
        return self.adapter.adapt(payload["hookEventName"], payload)

    def execution(self, conversation):
        session = self.captured("PreInvocation", conversation)["conversationId"]
        return self.store.current_execution("antigravity", session, None)

    def replay(self, conversation, *, until=None):
        results = []
        for payload in self.events:
            if (payload["conversationId"].startswith(conversation)
                    and payload["hookEventName"] != "PostInvocation"):
                results.append((payload, self.send(payload)))
                if until and until(payload):
                    break
        return results

    def claim_call(self):
        payload = dict(self.captured("PreToolUse", self.BACKGROUND))
        payload["toolCall"] = {"id": "call_claim", "name": "call_mcp_tool", "args": {
            "ServerName": "kanban", "ToolName": "claim_ticket", "Arguments": {"ticket": "X-1"}}}
        return payload

    def test_session_start_injects_the_nested_system_message(self):
        result = self.send(self.captured("SessionStart", self.BACKGROUND))
        handle = result.lifecycle["handle"]
        self.assertEqual(result.output, {"injectSteps": [{"systemMessage": {
            "systemMessage": f"Kanban workflow\n\nKanban work handle: {handle}"}}]})
        self.assertTrue(self.execution(self.BACKGROUND).lifecycle_capable)
        again = self.send(self.captured("SessionStart", self.BACKGROUND))
        self.assertEqual(again.lifecycle["handle"], handle)

    def test_resume_without_session_start_mints_once(self):
        resumed = self.captured("PreInvocation", self.BACKGROUND, -1)
        first = self.send(resumed)
        handle = self.execution(self.BACKGROUND).handle
        self.assertIn(handle, first.output["injectSteps"][0]["systemMessage"]["systemMessage"])
        later = dict(resumed, initialNumSteps=99)
        self.assertEqual(self.send(later).output, {})
        self.assertEqual(self.execution(self.BACKGROUND).handle, handle)

    def test_tool_calls_stay_neutral_and_failures_finish_the_operation(self):
        results = self.replay(self.BACKGROUND, until=lambda p: p["hookEventName"] == "PostToolUse")
        pre = [r for p, r in results if p["hookEventName"] == "PreToolUse"]
        self.assertEqual([r.output for r in pre], [None])
        self.assertEqual(results[-1][0]["error"], "file does not exist")
        execution = self.execution(self.BACKGROUND)
        self.assertFalse(self.store.has_active_tool_operations(
            execution.handle, execution.run_generation))

    def test_unknown_conversation_and_odd_calls_never_block_a_tool(self):
        self.assertIsNone(self.send(self.captured("PreToolUse", self.BACKGROUND)).output)
        self.send(self.captured("SessionStart", self.BACKGROUND))
        for call in (None, {}, {"name": "finish"}, {"name": "x", "id": "y" * 400}):
            payload = dict(self.captured("PreToolUse", self.BACKGROUND), toolCall=call)
            self.assertIsNone(self.send(payload).output)

    def test_stop_waits_for_background_work_then_releases(self):
        results = self.replay(self.BACKGROUND)
        stops = [r.lifecycle["status"] for p, r in results if p["hookEventName"] == "Stop"]
        self.assertEqual(stops, ["deferred_active_work", "observed", "observed"])

    def test_idle_stop_ignores_a_call_another_hook_denied(self):
        self.send(self.captured("SessionStart", self.BACKGROUND))
        self.send(self.captured("PreToolUse", self.BACKGROUND))
        result = self.send(self.captured("Stop", self.BACKGROUND, -1))
        self.assertEqual(result.lifecycle["status"], "observed")
        execution = self.execution(self.BACKGROUND)
        self.assertFalse(self.store.has_active_tool_operations(
            execution.handle, execution.run_generation))

    def test_finished_calls_are_pruned_and_the_conversation_stays(self):
        self.replay(self.BACKGROUND)
        handle = self.execution(self.BACKGROUND).handle
        count = lambda: self.store._connection.execute(
            "SELECT count(*) FROM tool_operations").fetchone()[0]
        self.assertGreater(count(), 0)
        self.store.cleanup(self.clock() + timedelta(days=8))
        self.assertEqual(count(), 0)
        self.assertEqual(self.execution(self.BACKGROUND).handle, handle)

    def test_every_stop_is_distinct(self):
        self.send(self.captured("SessionStart", self.BACKGROUND))
        stop = self.captured("Stop", self.BACKGROUND, -1)
        ids = {self.send(stop).lifecycle["operation_id"] for _ in range(2)}
        self.assertEqual(len(ids), 2)

    def test_new_turn_settles_the_previous_stop_and_later_invocations_do_not(self):
        self.send(self.captured("SessionStart", self.BACKGROUND))
        handle = self.execution(self.BACKGROUND).handle
        self.send(self.captured("Stop", self.BACKGROUND, -1))
        self.assertTrue(self.store.unsettled_stops(handle))
        self.send(dict(self.captured("PreInvocation", self.BACKGROUND), invocationNum=1))
        self.assertTrue(self.store.unsettled_stops(handle))
        self.send(self.captured("PreInvocation", self.BACKGROUND, -1))
        self.assertFalse(self.store.unsettled_stops(handle))

    def test_only_a_kanban_claim_is_gated(self):
        self.send(self.captured("SessionStart", self.BACKGROUND))
        with mock.patch.object(self.ingress, "settle_turn", return_value=False) as settle:
            denied = self.send(self.claim_call())
            self.assertEqual(denied.output, {"decision": "deny", "reason": UNSETTLED_STOP})
            other = self.claim_call()
            other["toolCall"]["id"] = "call_other"
            other["toolCall"]["args"]["ServerName"] = "elsewhere"
            self.assertIsNone(self.send(other).output)
            settle.assert_called_once()
            direct = dict(self.captured("PreToolUse", self.DIRECT_MCP),
                          conversationId=self.claim_call()["conversationId"])
            self.assertEqual(direct["toolCall"]["name"], "mcp_kanban_claim_ticket")
            self.assertEqual(self.send(direct).output["decision"], "deny")

    def test_a_start_that_failed_to_queue_is_retried(self):
        with mock.patch.object(self.store, "enqueue_register", return_value=False):
            with self.assertRaises(BridgeError):
                self.send(self.captured("SessionStart", self.BACKGROUND))
        handle = self.execution(self.BACKGROUND).handle
        result = self.send(self.captured("PreInvocation", self.BACKGROUND))
        self.assertIn(handle, result.output["injectSteps"][0]["systemMessage"]["systemMessage"])
        self.assertTrue(self.store.has_pending_register(handle))

    def test_subagent_conversation_gets_its_own_handle(self):
        self.replay(self.PARENT)
        self.replay(self.CHILD)
        parent, child = self.execution(self.PARENT), self.execution(self.CHILD)
        self.assertNotEqual(parent.handle, child.handle)
        self.assertIsNone(child.subagent_id)

    def test_contract_errors(self):
        start = self.captured("SessionStart", self.BACKGROUND)
        for event, payload in (
            ("PostInvocation", self.captured("PostInvocation", self.BACKGROUND)),
            ("Stop", start),
            ("SessionStart", dict(start, cwd="relative")),
            ("SessionStart", dict(start, conversationId="")),
        ):
            with self.assertRaises(BridgeError):
                self.adapter.adapt(event, payload)


if __name__ == "__main__":
    unittest.main()
