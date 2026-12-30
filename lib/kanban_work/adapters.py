"""Claude Code, Codex, Cursor, OpenCode, and Antigravity native Kanban lifecycle adapters."""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import Callable
from uuid import uuid5

from .events import EventIngestor, network_allowed
from .queue import SUPERVISOR_MAX_AGE
from .schema import CLAIM_TOOL, BridgeError, qualified_client_version, validate_local_handle
from .store import OPERATION_NAMESPACE, Execution, MAX_OPAQUE, Store
from .transcript import ResultWatch, transcript_size
from .transport import fetch_instructions


CLAUDE_EVENTS = frozenset({
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
    "PostToolUseFailure", "Stop", "StopFailure", "SessionEnd",
    "SubagentStart", "SubagentStop",
})
CODEX_EVENTS = frozenset({
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop",
    "SessionEnd", "SubagentStart", "SubagentStop",
})
CURSOR_EVENTS = frozenset({
    "sessionStart", "beforeSubmitPrompt", "preToolUse", "postToolUse",
    "postToolUseFailure", "stop", "sessionEnd", "subagentStart",
    "subagentStop", "preCompact",
})
ANTIGRAVITY_EVENTS = frozenset({
    "SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop",
})
START_SOURCES = {
    "claude": frozenset({"startup", "resume", "clear", "compact", "fork"}),
    "codex": frozenset({"startup", "resume", "clear", "compact"}),
}
FRESH_SOURCE_EVENTS = {
    "startup": "start", "resume": "resume", "clear": "clear", "fork": "start",
}
MCP_PREFIX = "mcp__kanban__"
VERSION_PATTERN = re.compile(r"\b\d+\.\d+\.\d+(?:[-+][A-Za-z0-9.-]+)?\b")
CURSOR_CLAIM_TOOL = f"MCP:{CLAIM_TOOL}"
OPENCODE_CLAIM_TOOL = f"kanban_{CLAIM_TOOL}"
ANTIGRAVITY_MCP_TOOLS = frozenset({"call_mcp_tool", "mcp_tool"})
# agy calls a tool it loaded up front by this name (captured over ACP).
ANTIGRAVITY_CLAIM_TOOL = f"mcp_kanban_{CLAIM_TOOL}"
UNSETTLED_STOP = "the board has not confirmed the previous turn's stop; retry the claim"
# Claude surfaces the MCP initialize instructions itself; the others get the
# same central text through the start hook.
HOOK_INSTRUCTION_HARNESSES = frozenset({"codex", "cursor", "opencode", "antigravity"})


def _hook_instructions(harness: str) -> str | None:
    if harness not in HOOK_INSTRUCTION_HARNESSES or not network_allowed():
        return None
    return fetch_instructions()


def _context(instructions: str | None, handle: str) -> str:
    line = f"Kanban work handle: {handle}"
    return f"{instructions.rstrip()}\n\n{line}" if instructions else line


@dataclass(frozen=True)
class AdapterResult:
    output: dict | None  # None prints nothing
    lifecycle: dict | None = None


def _bounded(value, name: str, *, optional: bool = False) -> str | None:
    if optional and value is None:
        return None
    if not isinstance(value, str) or not value.strip() or len(value) > MAX_OPAQUE:
        raise BridgeError(422, f"{name} must be a bounded nonempty identifier")
    return value


def _event_id(*parts: str | None) -> str:
    encoded = json.dumps(parts, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def _client_version(harness: str) -> str | None:
    binary = {"claude": "claude", "codex": "codex"}[harness]
    env = {key: value for key, value in os.environ.items()
           if key not in {"KANBAN_TOKEN", "KANBAN_TEST_TOKEN"}}
    try:
        result = subprocess.run(
            [binary, "--version"], stdin=subprocess.DEVNULL, capture_output=True,
            text=True, shell=False, timeout=2, env=env,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode:
        return None
    match = VERSION_PATTERN.search(result.stdout[:1024])
    return match.group(0) if match else None


class ClaudeCodexAdapter:
    def __init__(self, store: Store | None = None, ingress: EventIngestor | None = None, *,
                 now: Callable[[], datetime] | None = None,
                 version_provider: Callable[[str], str | None] | None = None,
                 instructions_provider: Callable[[str], str | None] | None = None):
        self.store = store or Store()
        self.now = now or (lambda: datetime.now(UTC))
        self.ingress = ingress or EventIngestor(self.store, now=self.now)
        self.version_provider = version_provider or _client_version
        self.instructions_provider = instructions_provider or _hook_instructions

    @staticmethod
    def _allow(updated_input: dict | None = None) -> dict:
        value = {
            "hookEventName": "PreToolUse",
            "permissionDecision": "allow",
        }
        if updated_input is not None:
            value["updatedInput"] = updated_input
        return {"hookSpecificOutput": value}

    @staticmethod
    def _deny(message: str) -> dict:
        return {"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": message,
        }}

    @staticmethod
    def _validate_event(harness: str, event_name: str, payload: dict):
        if harness not in {"claude", "codex"}:
            raise BridgeError(422, f"unsupported lifecycle harness {harness!r}")
        allowed = CLAUDE_EVENTS if harness == "claude" else CODEX_EVENTS
        if event_name not in allowed:
            raise BridgeError(422, f"unsupported {harness} hook event {event_name!r}")
        if not isinstance(payload, dict):
            raise BridgeError(422, "native hook payload must be an object")
        supplied = payload.get("hook_event_name")
        if supplied is not None and supplied != event_name:
            raise BridgeError(422, "hook_event_name does not match invoked event")

    @staticmethod
    def _native(payload: dict) -> tuple[str, str | None]:
        return (_bounded(payload.get("session_id"), "session_id"),
                _bounded(payload.get("agent_id"), "agent_id", optional=True))

    def _current(self, harness: str, session_id: str,
                 agent_id: str | None) -> Execution:
        execution = self.store.current_execution(harness, session_id, agent_id)
        if execution is None or execution.state == "ended":
            raise BridgeError(403, "native execution has no current Kanban work handle")
        return execution

    def _record(self, harness: str, event_name: str, execution: Execution, event_id: str,
                *, native_call_id: str | None = None) -> dict:
        payload = {
            "native_event_id": event_id,
            "handle": execution.handle,
            "run_generation": execution.run_generation,
        }
        if native_call_id is not None:
            payload["native_call_id"] = native_call_id
        return self.ingress.ingest_event(harness, event_name, payload)

    @staticmethod
    def _prompt_identifier(harness: str, payload: dict) -> str:
        name = "turn_id" if harness == "codex" else "prompt_id"
        return _bounded(payload.get(name), name)

    def _prompt_event_id(self, harness: str, session_id: str,
                         agent_id: str | None, prompt_id: str) -> str:
        return _event_id("prompt", harness, session_id, agent_id, prompt_id)

    def _unscoped_finish_owner(self, harness: str, session_id: str,
                               agent_id: str | None, native_call_id: str) -> str | None:
        for event_name in ("tool_success", "tool_failure"):
            record = self.store.native_event(
                harness,
                _event_id(event_name, harness, session_id, agent_id, native_call_id),
            )
            if record is not None and isinstance(record.get("handle"), str):
                return record["handle"]
        return None

    def _execution_from_record(self, harness: str, event_id: str,
                               description: str) -> Execution:
        record = self.store.native_event(harness, event_id)
        if record is None or not record["handle"] or not record["run_generation"]:
            raise BridgeError(409, f"cannot correlate {description} to a captured run generation")
        execution = self.store.get_execution(record["handle"])
        if execution is None or execution.run_generation != record["run_generation"]:
            raise BridgeError(409, f"captured {description} generation is unavailable")
        return execution

    def _execution_for_prompt(self, harness: str, payload: dict,
                              description: str) -> tuple[Execution, str]:
        session_id, agent_id = self._native(payload)
        prompt_id = self._prompt_identifier(harness, payload)
        event_id = self._prompt_event_id(harness, session_id, agent_id, prompt_id)
        return self._execution_from_record(harness, event_id, description), prompt_id

    def _child_start_event_id(self, harness: str, session_id: str, agent_id: str,
                              correlation_id: str, parent_generation: str) -> str:
        return _event_id(
            "subagent-start", harness, session_id, agent_id,
            correlation_id, parent_generation,
        )

    def _child_from_start(self, harness: str, session_id: str, agent_id: str,
                          correlation_id: str, description: str) -> Execution:
        matches = []
        for parent in self.store.executions_for_native(harness, session_id, None):
            event_id = self._child_start_event_id(
                harness, session_id, agent_id, correlation_id, parent.run_generation
            )
            record = self.store.native_event(harness, event_id)
            if record is not None:
                matches.append(record)
        if len(matches) != 1:
            raise BridgeError(
                409, f"cannot correlate {description} to an original child generation"
            )
        result = matches[0]["result"]
        if not isinstance(result, dict):
            raise BridgeError(409, f"captured {description} child start is incomplete")
        handle = result.get("handle")
        generation = result.get("run_generation")
        execution = self.store.get_execution(handle) if isinstance(handle, str) else None
        if execution is None or execution.run_generation != generation:
            raise BridgeError(409, f"captured {description} child generation is unavailable")
        return execution

    def _child_parent(self, harness: str, session_id: str,
                      correlation_id: str, payload: dict | None = None) -> Execution:
        if harness == "claude":
            prompt_event = self._prompt_event_id(harness, session_id, None, correlation_id)
            parent = self._execution_from_record(harness, prompt_event, "SubagentStart")
        else:
            parents = self.store.executions_for_native(harness, session_id, None)
            if len(parents) != 1:
                raise BridgeError(
                    409, "cannot correlate SubagentStart to one Codex parent generation"
                )
            parent = parents[0]
        if parent.state == "ended":
            raise BridgeError(409, "cannot correlate SubagentStart to an active parent generation")
        return parent

    def _execution_for_tool(self, harness: str, payload: dict) -> Execution:
        session_id, agent_id = self._native(payload)
        correlation_id = self._prompt_identifier(harness, payload)
        if agent_id is None:
            prompt_event = self._prompt_event_id(
                harness, session_id, None, correlation_id
            )
            return self._execution_from_record(harness, prompt_event, "PreToolUse")
        execution = self._child_from_start(
            harness, session_id, agent_id, correlation_id, "PreToolUse"
        )
        if execution.state == "ended":
            raise BridgeError(409, "captured PreToolUse child generation has ended")
        return execution

    def _write_claude_hint(self, handle: str):
        path = os.environ.get("CLAUDE_ENV_FILE")
        if not path:
            return
        try:
            with Path(path).open("a", encoding="utf-8") as stream:
                stream.write(f"export KANBAN_WORK_HANDLE='{handle}'\n")
        except OSError:
            return

    def _start_output(self, harness: str, lifecycle: dict) -> AdapterResult:
        handle = lifecycle["handle"]
        if harness == "claude":
            self._write_claude_hint(handle)
        context = _context(self.instructions_provider(harness), handle)
        return AdapterResult({"hookSpecificOutput": {
            "hookEventName": "SessionStart",
            "additionalContext": context,
        }}, lifecycle)

    def _end_previous(self, harness: str, execution: Execution, reason: str):
        for child in self.store.active_child_executions(harness, execution.native_session_id):
            self._record(
                harness, "end", child,
                _event_id("generation-boundary", harness, child.handle, reason),
            )
        self._record(
            harness, "end", execution,
            _event_id("generation-boundary", harness, execution.handle, reason),
        )

    def _session_start(self, harness: str, payload: dict) -> AdapterResult:
        session_id, agent_id = self._native(payload)
        if agent_id is not None:
            raise BridgeError(422, "SessionStart cannot identify a subagent")
        source = _bounded(payload.get("source"), "source")
        if source not in START_SOURCES[harness]:
            raise BridgeError(422, f"unsupported {harness} SessionStart source")
        if source == "compact":
            execution = self._current(harness, session_id, None)
            lifecycle = self._record(
                harness, "compaction", execution,
                _event_id("compact", harness, session_id, execution.run_generation,
                          payload.get("transcript_path")),
            )
            return self._start_output(harness, lifecycle)

        checkout = payload.get("cwd")
        if not isinstance(checkout, str) or not os.path.isabs(checkout):
            raise BridgeError(422, "cwd must be an absolute path")
        start_id = _event_id(
            "session-start", harness, session_id, source, payload.get("transcript_path")
        )
        prior_receipt = self.store.native_event(harness, start_id)
        if prior_receipt is not None and prior_receipt["result"] is not None:
            return self._start_output(harness, prior_receipt["result"])
        current = self.store.current_execution(harness, session_id, None)
        if current is not None and current.state != "ended":
            self._end_previous(harness, current, source)
        version = self.version_provider(harness)
        lifecycle = self.ingress.ingest_event(harness, FRESH_SOURCE_EVENTS[source], {
            "native_event_id": start_id,
            "native_session_id": session_id,
            "subagent_id": None,
            "checkout": checkout,
            "lifecycle_capable": qualified_client_version(harness, version),
        })
        return self._start_output(harness, lifecycle)

    def _subagent_start(self, harness: str, payload: dict) -> AdapterResult:
        session_id, agent_id = self._native(payload)
        if agent_id is None:
            raise BridgeError(422, "SubagentStart requires agent_id")
        correlation_id = self._prompt_identifier(harness, payload)
        parent = self._child_parent(harness, session_id, correlation_id, payload)
        checkout = payload.get("cwd", parent.checkout)
        if not isinstance(checkout, str) or not os.path.isabs(checkout):
            raise BridgeError(422, "cwd must be an absolute path")
        event_id = self._child_start_event_id(
            harness, session_id, agent_id, correlation_id, parent.run_generation
        )
        prior = self.store.native_event(harness, event_id)
        if prior is not None and prior["result"] is not None:
            lifecycle = prior["result"]
            prior_execution = self.store.get_execution(lifecycle["handle"])
            if prior_execution is None or prior_execution.state == "ended":
                raise BridgeError(409, "captured SubagentStart generation has ended")
        else:
            current = self.store.current_execution(harness, session_id, agent_id)
            if current is not None and current.state != "ended":
                self._record(
                    harness, "end", current,
                    _event_id("subagent-restart", harness, current.handle),
                )
            lifecycle = self.ingress.ingest_event(harness, "start", {
                "native_event_id": event_id,
                "native_session_id": session_id,
                "subagent_id": agent_id,
                "checkout": checkout,
                "lifecycle_capable": parent.lifecycle_capable,
            })
        child = self.store.get_execution(lifecycle["handle"])
        if child is not None:
            self._record(
                harness, "activity", child,
                _event_id(
                    "child-parent", harness, child.handle, parent.run_generation
                ),
            )
        return self._subagent_output(harness, lifecycle)

    def _subagent_output(self, harness: str, lifecycle: dict) -> AdapterResult:
        return AdapterResult({"hookSpecificOutput": {
            "hookEventName": "SubagentStart",
            "additionalContext": _context(self.instructions_provider(harness), lifecycle["handle"]),
        }}, lifecycle)

    def _subagent_stop(self, harness: str, payload: dict) -> AdapterResult:
        session_id, agent_id = self._native(payload)
        if agent_id is None:
            raise BridgeError(422, "SubagentStop requires agent_id")
        correlation_id = self._prompt_identifier(harness, payload)
        child = self._child_from_start(
            harness, session_id, agent_id, correlation_id, "SubagentStop"
        )
        if child.state == "ended":
            return AdapterResult({}, {
                "status": "dropped_old_generation", "handle": child.handle,
                "run_generation": child.run_generation,
            })
        lifecycle = self._record(
            harness, "end", child,
            _event_id("subagent-stop", harness, session_id, agent_id,
                      correlation_id, child.run_generation),
        )
        return AdapterResult({}, lifecycle)

    def _revive(self, harness: str, payload: dict, session_id: str,
                prompt_id: str) -> dict | None:
        """Mint a fresh generation when a prompt arrives for an ended one.

        A harness that reaps an idle process fires SessionEnd, then resumes
        the same native session on the next prompt. Claude Code cancels the
        SessionStart hooks of such a resume, so the prompt is the first event
        that can replace the ended generation and hand the agent a handle."""
        checkout = payload.get("cwd")
        if not isinstance(checkout, str) or not os.path.isabs(checkout):
            return None
        version = self.version_provider(harness)
        return self.ingress.ingest_event(harness, "resume", {
            "native_event_id": _event_id("prompt-revive", harness, session_id, prompt_id),
            "native_session_id": session_id,
            "subagent_id": None,
            "checkout": checkout,
            "lifecycle_capable": qualified_client_version(harness, version),
        })

    def _prompt(self, harness: str, payload: dict) -> AdapterResult:
        session_id, agent_id = self._native(payload)
        prompt_id = self._prompt_identifier(harness, payload)
        event_id = self._prompt_event_id(harness, session_id, agent_id, prompt_id)
        execution = self.store.current_execution(harness, session_id, agent_id)
        revived = None
        # Only Claude Code resumes a reaped process under the same native
        # session and accepts additionalContext on UserPromptSubmit. A prompt
        # that already has a receipt is a replay of the ended generation, not
        # a new turn, so it must not mint a generation it cannot hand over.
        if (harness == "claude" and agent_id is None and execution is not None
                and execution.state == "ended"
                and self.store.native_event(harness, event_id) is None):
            revived = self._revive(harness, payload, session_id, prompt_id)
        execution = self._current(harness, session_id, agent_id)
        lifecycle = self._record(harness, "activity", execution, event_id)
        # A new turn settles the previous turn's Stop; an unreachable board
        # leaves it for the claim gate, and the turn proceeds either way.
        self.ingress.settle_turn(execution.handle)
        if revived is None:
            return AdapterResult({}, lifecycle)
        return AdapterResult({"hookSpecificOutput": {
            "hookEventName": "UserPromptSubmit",
            "additionalContext": _context(
                self.instructions_provider(harness), execution.handle
            ) + "\nThe earlier handle ended with the resumed process; use this one.",
        }}, lifecycle)

    @staticmethod
    def _is_claim(tool_name: str) -> bool:
        return tool_name == MCP_PREFIX + CLAIM_TOOL

    def _tool_allow(self, harness: str, updated_input: dict | None = None) -> dict:
        # Codex rejects bare permissionDecision:allow. No decision lets the
        # call proceed; explicit allow is reserved for input rewrites.
        if harness == "codex" and updated_input is None:
            return {}
        return self._allow(updated_input)

    def _tool_start(self, harness: str, payload: dict) -> AdapterResult:
        try:
            tool_name = _bounded(payload.get("tool_name"), "tool_name")
            tool_input = payload.get("tool_input")
            claim = self._is_claim(tool_name)
            ambiguous_claim = False
            try:
                session_id, agent_id = self._native(payload)
                native_call_id = _bounded(payload.get("tool_use_id"), "tool_use_id")
                execution = self._execution_for_tool(harness, payload)
                unscoped = _event_id(
                    "tool-start", harness, session_id, agent_id, native_call_id
                )
                prior = self.store.native_event(harness, unscoped)
                exported = (
                    self._cursor_exported_handle(payload, session_id)
                    if harness == "cursor" else None
                )
                # A Cursor tool's generation marker outlives its start receipt.
                # Apply the same ownership and claim checks to either source.
                prior_handle = prior.get("handle") if prior is not None else None
                if prior is None and harness == "cursor":
                    owner = self._tool_generation_owner(
                        session_id, agent_id, native_call_id,
                        self._prompt_identifier("cursor", payload),
                    )
                    if owner is not None and owner.state == "ended":
                        prior_handle = owner.handle
                if prior_handle is not None and prior_handle != execution.handle:
                    prior_execution = self.store.get_execution(prior_handle)
                    unique_live = execution.state != "ended" and (
                        exported is not None
                        and exported.handle == execution.handle
                        or harness != "cursor"
                        or len(self._generation_matches(
                            session_id,
                            self._prompt_identifier(harness, payload),
                        )) == 1
                        or self._unique_live_transcript(
                            session_id, payload.get("transcript_path"),
                            execution,
                            self._generation_matches(
                                session_id,
                                self._prompt_identifier(harness, payload),
                            ) if harness == "cursor" else None,
                        )
                        or (
                            harness == "cursor"
                            and self._unique_live_child_parent(
                                harness, session_id, agent_id, payload,
                                execution, exported,
                            )
                        )
                        or (
                            harness == "cursor"
                            and execution.state != "ended"
                            and self.store.native_event(
                                "cursor", self._resume_marker(execution)
                            ) is not None
                        )
                    )
                    if (prior_execution is not None
                            and prior_execution.state == "ended"
                            and execution.handle != prior_execution.handle
                            and not unique_live):
                        current = self.store.current_execution(
                            harness, session_id, agent_id
                        )
                        if (claim and current is not None
                                and current.state != "ended"
                                and self.store.unsettled_stops(current.handle)):
                            ambiguous_claim = True
                        execution = prior_execution
                # A retained marker proves ownership but does not occupy
                # the unscoped receipt needed by a later completion.
                occupied_by = (
                    prior.get("handle") if prior is not None
                    else self._unscoped_finish_owner(
                        harness, session_id, agent_id, native_call_id
                    )
                )
                event_id = unscoped
                if occupied_by not in {None, execution.handle}:
                    event_id = _event_id(
                        "tool-start", harness, session_id, agent_id,
                        native_call_id, execution.run_generation,
                    )
            except BridgeError:
                return AdapterResult(self._tool_allow(harness))
            if ambiguous_claim:
                raise BridgeError(503, UNSETTLED_STOP)
            if claim:
                current = self.store.current_execution(harness, session_id, agent_id)
                if (current is not None and current.state != "ended"
                        and self.store.unsettled_stops(current.handle)
                        and (execution.state == "ended"
                             or execution.handle != current.handle)):
                    matches = (
                        self._generation_matches(
                            session_id, self._prompt_identifier(harness, payload)
                        ) if harness == "cursor" else []
                    )
                    owner = self._transcript_owner(
                        session_id, payload.get("transcript_path"),
                        matches or self.store.executions_for_native(
                            harness, session_id, None
                        ),
                    ) if harness == "cursor" else None
                    unique_ended = (
                        len(matches) == 1
                        and matches[0].state == "ended"
                        and matches[0].handle != current.handle
                    )
                    owned_elsewhere = (
                        owner is not None and owner.handle != current.handle
                    )
                    if not unique_ended and not owned_elsewhere:
                        raise BridgeError(503, UNSETTLED_STOP)
            if (claim and execution.state != "ended"
                    and not self.ingress.settle_turn(execution.handle)):
                raise BridgeError(503, UNSETTLED_STOP)
            prior_operation = self.store.tool_operation(
                execution.handle, native_call_id
            )
            already_active = bool(
                prior_operation is not None and prior_operation["active"]
            )
            lifecycle = self._record(
                harness, "tool_start", execution, event_id,
                native_call_id=native_call_id,
            )
            if harness == "cursor":
                self._remember_tool_generation(
                    session_id, agent_id, native_call_id, execution,
                    self._prompt_identifier("cursor", payload),
                    replace=not already_active,
                )
            return AdapterResult(self._tool_allow(harness), lifecycle)
        except BridgeError as error:
            return AdapterResult(self._deny(error.message))

    def _tool_finish(self, harness: str, event_name: str, payload: dict) -> AdapterResult:
        session_id, agent_id = self._native(payload)
        native_call_id = _bounded(payload.get("tool_use_id"), "tool_use_id")
        _bounded(payload.get("tool_name"), "tool_name")
        unscoped = _event_id("tool-start", harness, session_id, agent_id, native_call_id)
        event_id = unscoped
        try:
            execution = self._execution_for_tool(harness, payload)
            scoped = _event_id(
                "tool-start", harness, session_id, agent_id, native_call_id,
                execution.run_generation,
            )
            exported = (
                self._cursor_exported_handle(payload, session_id)
                if harness == "cursor" else None
            )
            unscoped_record = self.store.native_event(harness, unscoped)
            scoped_record = self.store.native_event(harness, scoped)
            unique_live = execution.state != "ended" and (
                exported is not None and exported.handle == execution.handle
                or harness != "cursor"
                or len(self._generation_matches(
                    session_id, self._prompt_identifier("cursor", payload)
                )) == 1
                or self._unique_live_transcript(
                    session_id, payload.get("transcript_path"), execution,
                    self._generation_matches(
                        session_id, self._prompt_identifier("cursor", payload)
                    ) if harness == "cursor" else None,
                )
                or (
                    harness == "cursor"
                    and self._unique_live_child_parent(
                        harness, session_id, agent_id, payload, execution,
                        exported,
                    )
                )
                or (
                    harness == "cursor"
                    and execution.state != "ended"
                    and self.store.native_event(
                        "cursor", self._resume_marker(execution)
                    ) is not None
                )
            )
            exported_owns = (
                exported is not None and exported.handle == execution.handle
            )
            resume_live = (
                harness == "cursor"
                and execution.state != "ended"
                and self.store.native_event(
                    "cursor", self._resume_marker(execution)
                ) is not None
            )
            parent_hint = (
                harness == "cursor"
                and agent_id is not None
                and exported is not None
                and self.store.current_execution("cursor", session_id, None) is not None
                and exported.handle == self.store.current_execution(
                    "cursor", session_id, None
                ).handle
            )
            incoming_generation = (
                self._prompt_identifier("cursor", payload)
                if harness == "cursor" else None
            )
            started_generation = (
                self._tool_start_generation(
                    session_id, agent_id, native_call_id, execution
                ) if harness == "cursor" else None
            )
            generation_mismatch = (
                started_generation is not None
                and incoming_generation != started_generation
            )
            if generation_mismatch:
                resume_live = False
                unique_live = False
                exported_owns = False
                recovered = self._tool_generation_owner(
                    session_id, agent_id, native_call_id, incoming_generation
                )
                if recovered is None or recovered.handle == execution.handle:
                    return AdapterResult({}, {
                        "status": "dropped_ended_generation",
                        "handle": execution.handle,
                        "run_generation": execution.run_generation,
                    })
                execution = recovered
                if execution.state == "ended":
                    finish_id = _event_id(
                        "tool_success" if event_name == "PostToolUse" else "tool_failure",
                        harness, session_id, agent_id, native_call_id,
                        execution.run_generation,
                    )
                    lifecycle = self._record(
                        harness,
                        "tool_success" if event_name == "PostToolUse" else "tool_failure",
                        execution, finish_id, native_call_id=native_call_id,
                    )
                    return AdapterResult({}, lifecycle)
                scoped = _event_id(
                    "tool-start", harness, session_id, agent_id, native_call_id,
                    execution.run_generation,
                )
                scoped_record = self.store.native_event(harness, scoped)
            matches = (
                self._generation_matches(session_id, incoming_generation)
                if harness == "cursor" else []
            )
            unique_generation = (
                len(matches) == 1 and matches[0].handle == execution.handle
            )
            unique_transcript = (
                harness == "cursor"
                and self._unique_live_transcript(
                    session_id, payload.get("transcript_path"), execution,
                    matches or None,
                )
            )
            unique_child = (
                harness == "cursor"
                and self._unique_live_child_parent(
                    harness, session_id, agent_id, payload, execution, exported
                )
            )
            transcript = payload.get("transcript_path")
            transcript_owner = (
                self._transcript_owner(
                    session_id, transcript,
                    matches or self.store.executions_for_native(
                        "cursor", session_id, None
                    ),
                ) if harness == "cursor" else None
            )
            transcript_contradicts = (
                harness == "cursor"
                and isinstance(transcript, str) and transcript
                and not unique_transcript
                and transcript_owner is not None
                and transcript_owner.handle != execution.handle
            )
            proven_live = unique_live and (
                exported is None
                or exported.handle == execution.handle
                or parent_hint
                or unique_transcript
                or unique_child
                or (unique_generation and not transcript_contradicts)
            )
            if (exported is not None
                    and exported.handle != execution.handle
                    and not resume_live
                    and not proven_live
                    and not parent_hint):
                unique_live = False
            if (not exported_owns and unscoped_record is not None
                    and scoped_record is not None
                    and unscoped_record.get("handle") != execution.handle
                    and not unique_live):
                recorded = self._execution_from_record(harness, unscoped, event_name)
                if recorded.state == "ended":
                    execution = recorded
                    event_id = unscoped
                elif scoped_record is not None:
                    event_id = scoped
            elif scoped_record is not None:
                event_id = scoped
            elif unscoped_record is None:
                raise BridgeError(409, f"cannot correlate {event_name} to a captured run generation")
            else:
                recorded = self._execution_from_record(harness, unscoped, event_name)
                if recorded.handle != execution.handle:
                    positively_identified = (
                        exported_owns
                        or unique_generation
                        or unique_transcript
                        or (
                            transcript_owner is not None
                            and transcript_owner.handle == execution.handle
                        )
                    )
                    if not (positively_identified and execution.state == "ended"):
                        execution = recorded
        except BridgeError as error:
            if harness == "cursor":
                unscoped_record = self.store.native_event(harness, unscoped)
                recorded = None
                if unscoped_record is not None:
                    recorded = self._execution_from_record(
                        harness, unscoped, event_name
                    )
                transcript = payload.get("transcript_path")
                owner = self._transcript_owner(
                    session_id, transcript,
                    self.store.executions_for_native("cursor", session_id, None),
                )
                conflict = (
                    "has ended" in error.message
                    or "active parent" in error.message
                    or "ended generation" in error.message
                    or "one Cursor generation" in error.message
                    or (
                        recorded is not None
                        and owner is not None
                        and owner.handle != recorded.handle
                    )
                )
                started = (
                    self._tool_start_generation(
                        session_id, agent_id, native_call_id, recorded
                    ) if recorded is not None else None
                )
                incoming = self._prompt_identifier("cursor", payload)
                if started is not None and incoming != started:
                    conflict = True
                if conflict or recorded is None:
                    return AdapterResult({}, {
                        "status": "dropped_ended_generation",
                    })
                execution = recorded
            else:
                execution = self._execution_from_record(harness, unscoped, event_name)
        normalized_event = "tool_success" if event_name == "PostToolUse" else "tool_failure"
        finish_id = _event_id(
            normalized_event, harness, session_id, agent_id, native_call_id
        )
        prior_finish = self.store.native_event(harness, finish_id)
        if (event_id != unscoped
                or (prior_finish is not None
                    and prior_finish.get("handle") != execution.handle)):
            finish_id = _event_id(
                normalized_event, harness, session_id, agent_id, native_call_id,
                execution.run_generation,
            )
        lifecycle = self._record(
            harness, normalized_event, execution, finish_id,
            native_call_id=native_call_id,
        )
        return AdapterResult({}, lifecycle)

    def _close_answered_calls(self, execution: Execution, transcript_path,
                              since: datetime) -> None:
        # A call another hook denied has a result but never gets a PostToolUse.
        open_calls = self.store.active_tool_call_ids(
            execution.handle, execution.run_generation, since)
        for call_id in ResultWatch(transcript_path).answered(open_calls):
            self.store.close_tool_operation(
                execution.handle, execution.run_generation, call_id, self.now())

    def _stop(self, harness: str, event_name: str, payload: dict) -> AdapterResult:
        execution, prompt_id = self._execution_for_prompt(harness, payload, event_name)
        if execution.state == "ended":
            return AdapterResult({}, {
                "status": "dropped_old_generation", "handle": execution.handle,
                "run_generation": execution.run_generation,
            })
        if harness == "claude" and (
            payload.get("background_tasks") or payload.get("session_crons")
        ):
            return AdapterResult({}, {
                "status": "deferred_active_work", "handle": execution.handle,
                "run_generation": execution.run_generation,
            })
        # Past the supervisor's age an unclosed operation or child is a leak,
        # not work: nothing renews it, so it must not suppress every later Stop.
        since = self.now() - SUPERVISOR_MAX_AGE
        if harness == "claude":
            self._close_answered_calls(execution, payload.get("transcript_path"), since)
        if (self.store.has_active_tool_operations(
                    execution.handle, execution.run_generation, since)
                or self.store.active_child_executions(
                    harness, execution.native_session_id, since)):
            return AdapterResult({}, {
                "status": "deferred_active_work", "handle": execution.handle,
                "run_generation": execution.run_generation,
            })
        lifecycle = self._record(
            harness, "stop", execution,
            _event_id("stop", harness, event_name, execution.handle, prompt_id),
        )
        return AdapterResult({}, lifecycle)

    def _session_end(self, harness: str, payload: dict) -> AdapterResult:
        session_id, agent_id = self._native(payload)
        executions = self.store.executions_for_native(harness, session_id, agent_id)
        if len(executions) != 1:
            raise BridgeError(
                409, "cannot correlate SessionEnd after a generation boundary; bounded expiry applies"
            )
        execution = executions[0]
        for child in self.store.active_child_executions(harness, session_id):
            self._record(
                harness, "end", child,
                _event_id("session-end-child", harness, session_id, child.subagent_id,
                          child.run_generation, payload.get("reason"),
                          payload.get("transcript_path")),
            )
        lifecycle = self._record(
            harness, "end", execution,
            _event_id("session-end", harness, session_id, agent_id,
                      payload.get("reason"), payload.get("transcript_path")),
        )
        return AdapterResult({}, lifecycle)

    def adapt(self, harness: str, event_name: str, payload: dict) -> AdapterResult:
        self._validate_event(harness, event_name, payload)
        if event_name == "SessionStart":
            return self._session_start(harness, payload)
        if event_name == "SubagentStart":
            return self._subagent_start(harness, payload)
        if event_name == "SubagentStop":
            return self._subagent_stop(harness, payload)
        if event_name == "UserPromptSubmit":
            return self._prompt(harness, payload)
        if event_name == "PreToolUse":
            return self._tool_start(harness, payload)
        if event_name in {"PostToolUse", "PostToolUseFailure"}:
            return self._tool_finish(harness, event_name, payload)
        if event_name in {"Stop", "StopFailure"}:
            return self._stop(harness, event_name, payload)
        if event_name == "SessionEnd":
            return self._session_end(harness, payload)
        raise BridgeError(422, f"unsupported {harness} hook event {event_name!r}")


def adapt_claude_codex(harness: str, event_name: str, payload: dict) -> AdapterResult:
    store = Store()
    try:
        executable = Path(__file__).resolve().parents[2] / "bin" / "kanban-work"

        transcript = payload.get("transcript_path") if harness == "claude" else None

        def start_supervisor(handle: str, native_call_id: str):
            argv = [sys.executable, str(executable), "supervise", handle, native_call_id]
            # Measured before the hook returns, so the call's result lies after it.
            offset = transcript_size(transcript)
            if offset is not None:
                argv += [transcript, str(offset)]
            try:
                subprocess.Popen(
                    argv,
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True,
                )
            except OSError:
                return

        ingress = EventIngestor(store, start_supervisor=start_supervisor)
        return ClaudeCodexAdapter(store, ingress).adapt(harness, event_name, payload)
    finally:
        store.close()


class CursorAdapter(ClaudeCodexAdapter):
    """Translate Cursor's native flat hook contract into shared lifecycle events."""

    @staticmethod
    def _allow(updated_input: dict | None = None) -> dict:
        value = {"permission": "allow"}
        if updated_input is not None:
            value["updated_input"] = updated_input
        return value

    @staticmethod
    def _deny(message: str) -> dict:
        return {"permission": "deny", "agent_message": message, "user_message": message}

    @staticmethod
    def _validate_event(harness: str, event_name: str, payload: dict):
        if harness != "cursor":
            raise BridgeError(422, f"unsupported lifecycle harness {harness!r}")
        if event_name not in CURSOR_EVENTS:
            raise BridgeError(422, f"unsupported cursor hook event {event_name!r}")
        if not isinstance(payload, dict):
            raise BridgeError(422, "native hook payload must be an object")
        if payload.get("hook_event_name") != event_name:
            raise BridgeError(422, "hook_event_name does not match invoked event")

    @staticmethod
    def _native(payload: dict) -> tuple[str, str | None]:
        return (
            _bounded(payload.get("conversation_id"), "conversation_id"),
            _bounded(payload.get("subagent_id"), "subagent_id", optional=True),
        )

    @staticmethod
    def _prompt_identifier(harness: str, payload: dict) -> str:
        return _bounded(payload.get("generation_id"), "generation_id")

    @staticmethod
    def _is_claim(tool_name: str) -> bool:
        return tool_name == CURSOR_CLAIM_TOOL

    def _start_output(self, harness: str, lifecycle: dict) -> AdapterResult:
        handle = lifecycle["handle"]
        return AdapterResult({
            "env": {"KANBAN_WORK_HANDLE": handle},
            "additional_context": _context(self.instructions_provider("cursor"), handle),
        }, lifecycle)

    def _legacy_prompt_event_id(self, session_id: str, generation_id: str) -> str:
        return _event_id("prompt", "cursor", session_id, None, generation_id)

    def _scoped_prompt_event_id(self, session_id: str, generation_id: str,
                                run_generation: str) -> str:
        return _event_id(
            "prompt", "cursor", session_id, None, generation_id, run_generation
        )

    def _start_receipt_id_for(self, session_id: str, transcript_path,
                              execution: Execution) -> str | None:
        start_id = self._existing_start_event_id(session_id, transcript_path)
        seen = set()
        while True:
            prior = self.store.native_event("cursor", start_id)
            if prior is None or not isinstance(prior.get("result"), dict):
                break
            handle = prior["result"].get("handle")
            if handle == execution.handle:
                return start_id
            if not isinstance(handle, str) or handle in seen:
                break
            seen.add(handle)
            start_id = self._existing_start_event_id(
                session_id, transcript_path, handle
            )
        for candidate in self.store.executions_for_native("cursor", session_id, None):
            chained = self._existing_start_event_id(
                session_id, transcript_path, candidate.handle
            )
            prior = self.store.native_event("cursor", chained)
            if (prior is not None and isinstance(prior.get("result"), dict)
                    and prior["result"].get("handle") == execution.handle):
                return chained
        return None

    def _start_event_id(self, session_id: str, transcript_path,
                        prior_handle: str | None = None,
                        nonce: int | None = None) -> str:
        parts = ["session-start", "cursor", session_id, transcript_path]
        if prior_handle is not None:
            parts.append(prior_handle)
        if nonce is not None:
            parts.append(str(nonce))
        return _event_id(*parts)

    def _existing_start_event_id(self, session_id: str, transcript_path,
                                 prior_handle: str | None = None) -> str:
        legacy = self._start_event_id(session_id, transcript_path, prior_handle)
        if self.store.native_event("cursor", legacy) is not None:
            return legacy
        nonce = self._succession_nonce(session_id)
        if nonce is not None:
            for item in range(nonce, 0, -1):
                candidate = self._start_event_id(
                    session_id, transcript_path, prior_handle, item
                )
                if self.store.native_event("cursor", candidate) is not None:
                    return candidate
        return legacy

    def _pending_start_event_id(self, session_id: str, transcript_path,
                                prior_handle: str | None = None) -> str:
        existing = self._existing_start_event_id(
            session_id, transcript_path, prior_handle
        )
        if self.store.native_event("cursor", existing) is not None:
            return existing
        nonce = self._succession_nonce(session_id)
        if nonce is not None:
            return self._start_event_id(
                session_id, transcript_path, prior_handle, nonce
            )
        return existing

    def _generation_matches(self, session_id: str, generation_id: str) -> list[Execution]:
        matches = []
        seen = set()
        for execution in self.store.executions_for_native("cursor", session_id, None):
            scoped_id = self._scoped_prompt_event_id(
                session_id, generation_id, execution.run_generation
            )
            if self.store.native_event("cursor", scoped_id) is None:
                continue
            if execution.handle not in seen:
                matches.append(execution)
                seen.add(execution.handle)
        legacy = self.store.native_event(
            "cursor", self._legacy_prompt_event_id(session_id, generation_id)
        )
        if legacy is not None and isinstance(legacy.get("handle"), str):
            execution = self.store.get_execution(legacy["handle"])
            if (execution is not None
                    and execution.run_generation == legacy.get("run_generation")
                    and execution.handle not in seen):
                matches.append(execution)
        return matches

    def _live_unbound(self, execution: Execution) -> bool:
        return not self.store.handle_has_activity("cursor", execution.handle)

    def _bind_live_generation(self, execution: Execution, session_id: str,
                              generation_id: str) -> Execution:
        self._record(
            "cursor", "activity", execution,
            self._scoped_prompt_event_id(
                session_id, generation_id, execution.run_generation
            ),
        )
        return execution

    def _terminal_marker(self, payload: dict) -> str | None:
        marker = payload.get("duration_ms")
        if marker is None:
            marker = payload.get("loop_count")
        if marker is None:
            return None
        return str(marker)

    def _terminal_receipt_id(self, session_id: str, event_name: str,
                             generation_id: str, run_generation: str,
                             payload: dict) -> str:
        return _event_id(
            "terminal", "cursor", session_id, event_name, generation_id,
            run_generation, payload.get("transcript_path"),
            payload.get("reason") or payload.get("status"),
            self._terminal_marker(payload),
        )

    def _latest_start_event_id(self, session_id: str, transcript_path) -> str:
        return _event_id("session-start-latest", "cursor", session_id, transcript_path)

    def _remember_latest_start(self, session_id: str, transcript_path,
                               execution: Execution, start_id: str) -> None:
        latest_id = self._latest_start_event_id(session_id, transcript_path)
        prior = self.store.native_event("cursor", latest_id)
        result = {
            "handle": execution.handle,
            "run_generation": execution.run_generation,
            "start_id": start_id,
        }
        if prior is None:
            self.store.begin_native_event(
                "cursor", latest_id, "start-latest",
                execution.handle, execution.run_generation, self.now(),
            )
            self.store.finish_native_event("cursor", latest_id, result, self.now())
            self.store.rebind_native_event(
                "cursor", latest_id, execution.handle, execution.run_generation
            )
            return
        self.store.finish_native_event("cursor", latest_id, result, self.now())
        self.store.rebind_native_event(
            "cursor", latest_id, execution.handle, execution.run_generation
        )

    def _latest_start_execution(self, session_id: str, transcript_path) -> Execution | None:
        record = self.store.native_event(
            "cursor", self._latest_start_event_id(session_id, transcript_path)
        )
        if record is None or not isinstance(record.get("result"), dict):
            return None
        handle = record["result"].get("handle")
        generation = record["result"].get("run_generation")
        execution = self.store.get_execution(handle) if isinstance(handle, str) else None
        if execution is None or execution.run_generation != generation:
            return None
        self.store.touch_native_event(
            "cursor", self._latest_start_event_id(session_id, transcript_path),
            execution.handle, self.now(),
        )
        return execution

    def _transcript_chain_handles(self, session_id: str, transcript_path) -> set[str]:
        cache = getattr(self, "_transcript_chain_cache", None)
        if cache is None:
            cache = {}
            self._transcript_chain_cache = cache
        key = (session_id, transcript_path)
        cached = cache.get(key)
        if cached is not None:
            return cached
        handles: set[str] = set()
        start_id = self._existing_start_event_id(session_id, transcript_path)
        seen = set()
        while True:
            record = self.store.native_event("cursor", start_id)
            if record is None or not isinstance(record.get("result"), dict):
                latest = self._latest_start_execution(session_id, transcript_path)
                if latest is not None:
                    handles.add(latest.handle)
                break
            handle = record["result"].get("handle")
            if not isinstance(handle, str) or handle in seen:
                break
            handles.add(handle)
            seen.add(handle)
            start_id = self._existing_start_event_id(
                session_id, transcript_path, handle
            )
        cache[key] = handles
        return handles

    def _execution_on_transcript_chain(self, session_id: str, transcript_path,
                                       execution: Execution) -> bool:
        return execution.handle in self._transcript_chain_handles(
            session_id, transcript_path
        )

    def _transcript_matches(self, session_id: str, transcript_path,
                            matches: list[Execution]) -> list[Execution]:
        if not isinstance(transcript_path, str) or not transcript_path:
            return []
        # Current runs store the transcript per handle. Walking the full
        # succession chain for every hook probes every nonce for every run.
        # Only legacy or incomplete runs need the start receipts.
        hits = []
        for match in matches:
            known = self._known_transcript(match)
            if known == transcript_path or (
                    known is None
                    and not self._started_without_transcript(match)
                    and self._execution_on_transcript_chain(session_id, transcript_path, match)):
                hits.append(match)
        return hits

    def _transcript_owner(self, session_id: str, transcript_path,
                          matches: list[Execution]) -> Execution | None:
        hits = self._transcript_matches(session_id, transcript_path, matches)
        if len(hits) == 1:
            return hits[0]
        return None

    def _transcript_excludes_live(self, session_id: str, transcript_path,
                                  matches: list[Execution]) -> bool:
        hits = self._transcript_matches(session_id, transcript_path, matches)
        if not hits:
            return False
        current = self.store.current_execution("cursor", session_id, None)
        if (current is not None and current.state != "ended"
                and self._started_without_transcript(current)):
            return False
        return current is None or all(hit.handle != current.handle for hit in hits)

    def _scoped_terminal_marker(self, execution: Execution) -> str:
        return _event_id("terminal-scoped", "cursor", execution.handle)

    def _mark_scoped_terminal(self, execution: Execution) -> None:
        marker = self._scoped_terminal_marker(execution)
        if self.store.native_event("cursor", marker) is None:
            self._record("cursor", "activity", execution, marker)

    def _session_start_marker(self, execution: Execution) -> str:
        return _event_id("session-start-bound", "cursor", execution.handle)

    def _mark_session_start(self, execution: Execution) -> None:
        marker = self._session_start_marker(execution)
        if self.store.native_event("cursor", marker) is None:
            self._record("cursor", "activity", execution, marker)

    def _legacy_terminal_receipt(self, session_id: str, generation_id: str,
                                 execution: Execution, payload: dict,
                                 description: str) -> bool:
        if description != "sessionEnd":
            return False
        if self.store.native_event(
                "cursor", self._scoped_terminal_marker(execution)) is not None:
            return False
        event_id = _event_id(
            "session-end", "cursor", session_id, generation_id,
            execution.run_generation, payload.get("reason"),
            payload.get("transcript_path"),
        )
        return self.store.native_event("cursor", event_id) is not None

    def _execution_from_receipt(self, receipt_id: str) -> Execution | None:
        prior = self.store.native_event("cursor", receipt_id)
        if prior is None or not isinstance(prior.get("handle"), str):
            return None
        execution = self.store.get_execution(prior["handle"])
        if execution is None or execution.run_generation != prior.get("run_generation"):
            return None
        return execution

    def _cursor_handle_value(self, raw, session_id: str) -> Execution | None:
        if not isinstance(raw, str) or not raw:
            return None
        try:
            handle = validate_local_handle(raw)
        except BridgeError:
            return None
        execution = self.store.get_execution(handle)
        if (execution is None or execution.harness != "cursor"
                or execution.native_session_id != session_id
                or execution.subagent_id is not None):
            return None
        return execution

    def _cursor_exported_handle(self, payload: dict, session_id: str) -> Execution | None:
        explicit = self._cursor_handle_value(
            payload.get("kanban_work_handle"), session_id
        )
        if explicit is not None:
            return explicit
        return self._cursor_handle_value(
            os.environ.get("KANBAN_WORK_HANDLE"), session_id
        )

    def _cursor_handle_consistent(self, execution: Execution, session_id: str,
                                  generation_id: str) -> bool:
        matches = self._generation_matches(session_id, generation_id)
        if len(matches) == 1 and matches[0].handle != execution.handle:
            return False
        if execution.state == "ended":
            return any(match.handle == execution.handle for match in matches)
        return (
            any(match.handle == execution.handle for match in matches)
            or self._live_unbound(execution)
        )

    def _unique_live_transcript(self, session_id: str, transcript_path,
                                execution: Execution,
                                matches: list[Execution] | None = None) -> bool:
        if execution.state == "ended":
            return False
        if not isinstance(transcript_path, str) or not transcript_path:
            return False
        candidates = matches if matches is not None else self.store.executions_for_native(
            "cursor", session_id, None
        )
        owners = self._transcript_matches(session_id, transcript_path, candidates)
        return len(owners) == 1 and owners[0].handle == execution.handle

    def _unique_live_child_parent(self, harness: str, session_id: str,
                                  agent_id: str | None, payload: dict,
                                  execution: Execution,
                                  exported: Execution | None) -> bool:
        if harness != "cursor" or agent_id is None or execution.state == "ended":
            return False
        parent = self.store.current_execution("cursor", session_id, None)
        if parent is None or parent.state == "ended":
            return False
        if exported is not None and exported.handle == parent.handle:
            return True
        matches = self._generation_matches(
            session_id, self._prompt_identifier("cursor", payload)
        )
        transcript = payload.get("transcript_path")
        if self._unique_live_transcript(session_id, transcript, parent, matches):
            return True
        # The generation on a child tool belongs to its parent. An inherited
        # handle can be stale even when the completion has no transcript.
        return (
            exported is not None and exported.ended
            and self._child_parent_generation_matches(parent, matches)
            and not self._transcript_excludes_live(
                session_id, transcript,
                self.store.executions_for_native("cursor", session_id, None),
            )
        )

    def _child_parent_generation_matches(self, parent: Execution,
                                         matches: list[Execution], *,
                                         unique_transcript: bool = False) -> bool:
        return any(match.handle == parent.handle for match in matches) and (
            unique_transcript or len(matches) == 1
            or self.store.native_event("cursor", self._resume_marker(parent)) is not None
        )

    def _cursor_workspace(self, payload: dict) -> str:
        roots = payload.get("workspace_roots")
        if (not isinstance(roots, list) or len(roots) != 1
                or not isinstance(roots[0], str) or not os.path.isabs(roots[0])):
            raise BridgeError(422, "Cursor lifecycle requires exactly one workspace root")
        return roots[0]

    def _transcript_event_id(self, handle: str) -> str:
        return _event_id("session-transcript", "cursor", handle)

    def _remember_transcript(self, execution: Execution, transcript_path) -> None:
        if not isinstance(transcript_path, str) or not transcript_path:
            return
        event_id = self._transcript_event_id(execution.handle)
        if self.store.native_event("cursor", event_id) is None:
            self.store.begin_native_event(
                "cursor", event_id, "activity", execution.handle,
                execution.run_generation, self.now(),
            )
            self.store.finish_native_event(
                "cursor", event_id,
                {"handle": execution.handle, "transcript_path": transcript_path},
                self.now(),
            )

    def _known_transcript(self, execution: Execution) -> str | None:
        record = self.store.native_event(
            "cursor", self._transcript_event_id(execution.handle)
        )
        if record is None or not isinstance(record.get("result"), dict):
            return None
        path = record["result"].get("transcript_path")
        return path if isinstance(path, str) and path else None

    def _missing_transcript_event_id(self, handle: str) -> str:
        return _event_id("session-transcript-missing", "cursor", handle)

    def _mark_missing_start_transcript(self, execution: Execution) -> None:
        event_id = self._missing_transcript_event_id(execution.handle)
        if self.store.native_event("cursor", event_id) is None:
            self.store.begin_native_event(
                "cursor", event_id, "activity", execution.handle,
                execution.run_generation, self.now(),
            )
            self.store.finish_native_event(
                "cursor", event_id, {"handle": execution.handle}, self.now(),
            )

    def _started_without_transcript(self, execution: Execution) -> bool:
        return (
            self.store.native_event(
                "cursor", self._missing_transcript_event_id(execution.handle)
            ) is not None
            and self._known_transcript(execution) is None
        )

    def _ensure_registered(self, execution: Execution) -> None:
        if execution.work_session_id or self.store.has_pending_register(execution.handle):
            return
        if not self.store.enqueue_register(execution.handle, {
            "harness": execution.harness,
            "native_session_id": execution.native_session_id,
            "subagent_id": execution.subagent_id,
            "run_generation": execution.run_generation,
            "handle": execution.handle,
            "label": execution.label,
            "repo": execution.repo,
            "lifecycle_capable": execution.lifecycle_capable,
        }, str(uuid5(OPERATION_NAMESPACE, f"register\0{execution.handle}")), self.now()):
            raise BridgeError(503, "lifecycle queue is full")

    def _resume_marker(self, execution: Execution) -> str:
        return _event_id("prompt-resume", "cursor", execution.handle)

    def _mark_resume(self, execution: Execution) -> None:
        marker = self._resume_marker(execution)
        if self.store.native_event("cursor", marker) is None:
            self._record("cursor", "activity", execution, marker)
        else:
            self.store.touch_native_event(
                "cursor", marker, execution.handle, self.now(),
            )

    def _latest_prompt_event_id(self, handle: str) -> str:
        return _event_id("latest-prompt", "cursor", handle)

    def _remember_latest_prompt(self, execution: Execution, generation: str) -> None:
        latest_id = self._latest_prompt_event_id(execution.handle)
        result = {
            "handle": execution.handle,
            "run_generation": execution.run_generation,
            "generation_id": generation,
        }
        prior = self.store.native_event("cursor", latest_id)
        if prior is None:
            self.store.begin_native_event(
                "cursor", latest_id, "prompt-latest",
                execution.handle, execution.run_generation, self.now(),
            )
        self.store.finish_native_event("cursor", latest_id, result, self.now())

    def _init_latest_prompt(self, execution: Execution, generation: str) -> None:
        if self._latest_prompt_generation(execution) is None:
            self._remember_latest_prompt(execution, generation)

    def _prompt_submit_event_id(self, session_id: str, generation: str,
                                run_generation: str) -> str:
        return _event_id(
            "prompt-submit", "cursor", session_id, generation, run_generation
        )

    def _tool_generation_event_id(self, session_id: str, agent_id: str | None,
                                  native_call_id: str, run_generation: str) -> str:
        return _event_id(
            "tool-generation", "cursor", session_id, agent_id,
            native_call_id, run_generation,
        )

    def _remember_tool_generation(self, session_id: str, agent_id: str | None,
                                  native_call_id: str, execution: Execution,
                                  generation: str, *, replace: bool = True) -> None:
        event_id = self._tool_generation_event_id(
            session_id, agent_id, native_call_id, execution.run_generation
        )
        prior = self.store.native_event("cursor", event_id)
        if prior is not None:
            # A new use of the call ID renews its retention even if the
            # generation is unchanged. Replays cannot retarget an active call.
            if not replace:
                return
            self.store.finish_native_event(
                "cursor", event_id,
                {"handle": execution.handle, "generation_id": generation},
                self.now(),
            )
            return
        self.store.begin_native_event(
            "cursor", event_id, "tool-generation", execution.handle,
            execution.run_generation, self.now(),
        )
        self.store.finish_native_event(
            "cursor", event_id,
            {"handle": execution.handle, "generation_id": generation},
            self.now(),
        )

    def _tool_generation_owner(self, session_id: str, agent_id: str | None,
                               native_call_id: str,
                               generation: str | None) -> Execution | None:
        if not generation:
            return None
        found = []
        for candidate in self.store.executions_for_native(
                "cursor", session_id, agent_id):
            if self._tool_start_generation(
                    session_id, agent_id, native_call_id, candidate
            ) == generation:
                found.append(candidate)
        if len(found) == 1:
            return found[0]
        return None

    def _tool_start_generation(self, session_id: str, agent_id: str | None,
                               native_call_id: str,
                               execution: Execution) -> str | None:
        record = self.store.native_event(
            "cursor",
            self._tool_generation_event_id(
                session_id, agent_id, native_call_id, execution.run_generation
            ),
        )
        if record is None or not isinstance(record.get("result"), dict):
            return None
        generation = record["result"].get("generation_id")
        return generation if isinstance(generation, str) and generation else None

    def _succession_event_id(self, session_id: str) -> str:
        return _event_id("succession", "cursor", session_id)

    def _succession_nonce(self, session_id: str) -> int | None:
        record = self.store.native_event("cursor", self._succession_event_id(session_id))
        if record is None or not isinstance(record.get("result"), dict):
            return None
        nonce = record["result"].get("nonce")
        return nonce if isinstance(nonce, int) else None

    def _next_succession(self, session_id: str) -> int:
        nonce = (self._succession_nonce(session_id) or 0) + 1
        event_id = self._succession_event_id(session_id)
        result = {"nonce": nonce}
        if self.store.native_event("cursor", event_id) is None:
            self.store.begin_native_event(
                "cursor", event_id, "succession", None, None, self.now(),
            )
        self.store.finish_native_event("cursor", event_id, result, self.now())
        return nonce

    def _resume_mint_marker(self, handle: str) -> str:
        return _event_id("prompt-resume-mint", "cursor", handle)

    def _mark_resume_mint(self, execution: Execution, generation: str | None = None,
                          transcript_path=None) -> None:
        marker = self._resume_mint_marker(execution.handle)
        result = {"handle": execution.handle}
        if isinstance(generation, str) and generation:
            result["generation_id"] = generation
        if isinstance(transcript_path, str) and transcript_path:
            result["transcript_path"] = transcript_path
        if self.store.native_event("cursor", marker) is None:
            self.store.begin_native_event(
                "cursor", marker, "activity", execution.handle,
                execution.run_generation, self.now(),
            )
            self.store.finish_native_event(
                "cursor", marker, result, self.now(),
            )
            return
        prior = self.store.native_event("cursor", marker)
        if (isinstance(prior, dict) and isinstance(prior.get("result"), dict)
                and prior["result"].get("generation_id") is None
                and "generation_id" in result):
            self.store.finish_native_event(
                "cursor", marker, {**prior["result"], **result}, self.now(),
            )

    def _refresh_cli_binding(self, execution: Execution, session_id: str) -> None:
        event_id = self._scoped_prompt_event_id(
            session_id, session_id, execution.run_generation
        )
        if self.store.native_event("cursor", event_id) is None:
            self._record("cursor", "activity", execution, event_id)
            return
        self.store.touch_native_event(
            "cursor", event_id, execution.handle, self.now(),
        )

    def _latest_prompt_generation(self, execution: Execution) -> str | None:
        record = self.store.native_event(
            "cursor", self._latest_prompt_event_id(execution.handle)
        )
        if record is None or not isinstance(record.get("result"), dict):
            return None
        generation = record["result"].get("generation_id")
        return generation if isinstance(generation, str) and generation else None

    def _interrupted_prompt_resume(self, session_id: str, generation: str,
                                   execution: Execution,
                                   transcript_path=None) -> bool:
        predecessors = [None]
        predecessors.extend(
            item.handle for item in self.store.executions_for_native(
                "cursor", session_id, None
            )
            if item.state == "ended"
        )
        predecessors.append(execution.handle)
        nonces = [None]
        current_nonce = self._succession_nonce(session_id)
        if current_nonce is not None:
            nonces.extend(range(1, current_nonce + 1))
        for predecessor in predecessors:
            for nonce in nonces:
                revive_parts = [
                    "prompt-revive", "cursor", session_id, generation,
                    predecessor,
                ]
                if nonce is not None:
                    revive_parts.append(str(nonce))
                start_id = _event_id(*revive_parts)
                expected = str(uuid5(
                    OPERATION_NAMESPACE, f"native-handle\0cursor\0{start_id}"
                ))
                if execution.handle == expected:
                    return True
        marker = self.store.native_event(
            "cursor", self._resume_mint_marker(execution.handle)
        )
        if marker is None:
            return False
        result = marker.get("result") if isinstance(marker, dict) else None
        if isinstance(result, dict):
            recorded = result.get("generation_id")
            if isinstance(recorded, str) and recorded and recorded != generation:
                return False
            recorded_transcript = result.get("transcript_path")
            if (isinstance(recorded_transcript, str) and recorded_transcript
                    and isinstance(transcript_path, str) and transcript_path
                    and recorded_transcript != transcript_path):
                return False
        return True

    def _is_resume_prompt(self, execution: Execution, generation: str,
                          transcript_path) -> bool:
        marker = self.store.native_event(
            "cursor", self._resume_mint_marker(execution.handle)
        )
        result = marker.get("result") if marker else None
        if not isinstance(result, dict) or result.get("generation_id") != generation:
            return False
        recorded = result.get("transcript_path")
        return not recorded or not transcript_path or recorded == transcript_path

    def _fresh_succession_id(self, session_id: str, existing_ids: list[str],
                             current_live: bool) -> tuple[str, int | None]:
        for event_id in existing_ids:
            if self.store.native_event("cursor", event_id) is not None:
                return event_id, None
        nonce = self._succession_nonce(session_id)
        if current_live:
            if nonce is None:
                nonce = self._next_succession(session_id)
            return "", nonce
        nonce = self._next_succession(session_id)
        return "", nonce

    def _cursor_parent_execution(self, session_id: str, generation_id: str,
                                 description: str, *, transcript_path,
                                 recover_incomplete: bool,
                                 payload: dict | None = None) -> Execution:
        # Cursor can reuse generation_id after a session restart, and the
        # conversation transcript is not a unique run identity. Prefer a
        # unique generation receipt, then a transcript that identifies only
        # one matching start, then a live owner.
        matches = self._generation_matches(session_id, generation_id)
        current = self.store.current_execution("cursor", session_id, None)
        if payload is not None:
            exported = self._cursor_exported_handle(payload, session_id)
            transcript_owner = self._transcript_owner(
                session_id, transcript_path, matches or self.store.executions_for_native(
                    "cursor", session_id, None
                )
            )
            learning_transcript = (
                current is not None and current.state != "ended"
                and self._started_without_transcript(current)
            )
            transcript_conflict = (
                isinstance(transcript_path, str) and transcript_path
                and not learning_transcript
                and (
                    self._transcript_excludes_live(
                        session_id, transcript_path, matches
                    )
                    or (
                        transcript_owner is not None
                        and exported is not None
                        and transcript_owner.handle != exported.handle
                    )
                )
            )
            if (exported is not None
                    and self._cursor_handle_consistent(
                        exported, session_id, generation_id
                    )
                    and not transcript_conflict):
                current = self.store.current_execution("cursor", session_id, None)
                if (exported.state == "ended" and current is not None
                        and current.state != "ended"
                        and self.store.native_event(
                            "cursor", self._resume_marker(current)
                        ) is not None
                        and any(match.handle == current.handle for match in matches)
                        and (transcript_owner is None
                             or transcript_owner.handle == current.handle
                             or self._started_without_transcript(current))
                        and not (
                            isinstance(transcript_path, str) and transcript_path
                            and transcript_owner is not None
                            and transcript_owner.handle == exported.handle
                            and not self._started_without_transcript(current)
                        )):
                    self._remember_transcript(current, transcript_path)
                    return current
                self._remember_transcript(exported, transcript_path)
                return exported
        if len(matches) == 1:
            self._remember_transcript(matches[0], transcript_path)
            return matches[0]
        if (current is not None and current.state != "ended"
                and self._started_without_transcript(current)
                and any(match.handle == current.handle for match in matches)
                and isinstance(transcript_path, str) and transcript_path):
            self._remember_transcript(current, transcript_path)
            return current
        if self._transcript_excludes_live(session_id, transcript_path, matches):
            owned = self._transcript_owner(session_id, transcript_path, matches)
            if owned is not None:
                return owned
            raise BridgeError(
                409, f"cannot correlate {description} to one Cursor generation"
            )
        owned = self._transcript_owner(session_id, transcript_path, matches)
        if owned is not None:
            return owned
        if (current is not None and current.state != "ended"
                and any(match.handle == current.handle for match in matches)):
            return current
        if (recover_incomplete and current is not None
                and current.state != "ended" and self._live_unbound(current)):
            return self._bind_live_generation(current, session_id, generation_id)
        if len(matches) > 1:
            raise BridgeError(
                409, f"cannot correlate {description} to one Cursor generation"
            )
        raise BridgeError(
            409, f"cannot correlate {description} to a captured run generation"
        )

    def _cursor_terminal_execution(self, session_id: str, generation_id: str,
                                   payload: dict, description: str) -> Execution:
        exported = self._cursor_exported_handle(payload, session_id)
        matches = self._generation_matches(session_id, generation_id)
        execution = None
        receipt_owners = []
        legacy_owners = []
        retained = self.store.executions_for_native("cursor", session_id, None)
        for match in retained:
            receipt = self._execution_from_receipt(
                self._terminal_receipt_id(
                    session_id, description, generation_id,
                    match.run_generation, payload,
                )
            )
            if receipt is not None:
                receipt_owners.append(match)
            elif self._legacy_terminal_receipt(
                    session_id, generation_id, match, payload, description):
                legacy_owners.append(match)
        transcript = payload.get("transcript_path")
        receipt_owner = receipt_owners[0] if len(receipt_owners) == 1 else None
        transcript_owner = self._transcript_owner(
            session_id, transcript, matches or retained
        )
        if (receipt_owner is not None and receipt_owner.state == "ended"
                and description == "sessionEnd"):
            return receipt_owner
        if (receipt_owner is not None and receipt_owner.state == "ended"
                and transcript_owner is not None
                and transcript_owner.handle == receipt_owner.handle):
            return receipt_owner
        if (exported is not None
                and matches
                and self._cursor_handle_consistent(
                    exported, session_id, generation_id
                )
                and not (
                    isinstance(transcript, str) and transcript
                    and (
                        self._transcript_excludes_live(
                            session_id, transcript, matches
                        )
                        or (
                            transcript_owner is not None
                            and transcript_owner.handle != exported.handle
                        )
                    )
                )
                and (receipt_owner is None
                     or receipt_owner.handle == exported.handle
                     or (exported.state != "ended"
                         and transcript_owner is not None
                         and transcript_owner.handle == exported.handle))):
            execution = exported
        elif (len(legacy_owners) == 1
                and not (len(matches) == 1
                         and matches[0].handle == legacy_owners[0].handle)
                and exported is not None
                and exported.state != "ended"
                and exported.handle != legacy_owners[0].handle
                and self._cursor_handle_consistent(
                    exported, session_id, generation_id
                )
                and (transcript_owner is None
                     or transcript_owner.handle == exported.handle)):
            execution = exported
        elif len(legacy_owners) == 1:
            return legacy_owners[0]
        elif receipt_owner is not None:
            owner = receipt_owner
            current = self.store.current_execution("cursor", session_id, None)
            known_current = (
                self._known_transcript(current) if current is not None else None
            )
            if (current is not None
                    and owner.handle != current.handle
                    and isinstance(transcript, str) and transcript
                    and isinstance(known_current, str)
                    and known_current != transcript):
                return owner
            resume_inherited = (
                current is not None
                and current.state != "ended"
                and exported is not None
                and exported.state == "ended"
                and exported.handle == owner.handle
                and self.store.native_event(
                    "cursor", self._resume_marker(current)
                ) is not None
            )
            if (exported is not None and exported.handle == owner.handle
                    and current is not None
                    and owner.handle != current.handle
                    and not resume_inherited):
                return owner
            if (description == "stop" and current is not None
                    and current.state != "ended"
                    and owner.handle != current.handle
                    and any(match.handle == current.handle for match in matches)
                    and not self._transcript_excludes_live(
                        session_id, transcript, matches
                    )
                    and (transcript_owner is None
                         or transcript_owner.handle == current.handle)
                    and self._execution_from_receipt(
                        self._terminal_receipt_id(
                            session_id, description, generation_id,
                            current.run_generation, payload,
                        )
                    ) is None):
                execution = current
            else:
                return owner
        elif len(matches) == 1:
            execution = matches[0]
        elif self._transcript_excludes_live(
                session_id, payload.get("transcript_path"), matches):
            owned = self._transcript_owner(
                session_id, payload.get("transcript_path"), matches
            )
            if owned is not None:
                execution = owned
        else:
            owned = self._transcript_owner(
                session_id, payload.get("transcript_path"), matches
            )
            if owned is not None:
                execution = owned
            elif len(matches) > 1:
                current = self.store.current_execution("cursor", session_id, None)
                transcript = payload.get("transcript_path")
                live_ok = (
                    description != "sessionEnd" or (
                        isinstance(transcript, str) and transcript
                    ) or generation_id == session_id
                ) and (
                    not transcript
                    or not self._transcript_matches(session_id, transcript, matches)
                    or any(match.handle == current.handle
                           for match in self._transcript_matches(
                               session_id, transcript, matches
                           ) if current is not None)
                )
                if (current is not None and current.state != "ended"
                        and any(match.handle == current.handle for match in matches)
                        and live_ok):
                    execution = current
        current = self.store.current_execution("cursor", session_id, None)
        transcript = payload.get("transcript_path")
        established = (
            receipt_owner is not None
            or (
                exported is not None
                and execution is not None
                and exported.handle == execution.handle
            )
        )
        inherited_resume = (
            current is not None and current.state != "ended"
            and self._started_without_transcript(current)
            and self.store.native_event(
                "cursor", self._resume_marker(current)
            ) is not None
            and exported is not None
            and exported.state == "ended"
        )
        if ((not established or inherited_resume) and current is not None
                and current.state != "ended"
                and self._started_without_transcript(current)
                and any(match.handle == current.handle for match in matches)
                and isinstance(transcript, str) and transcript
                and (execution is None or execution.handle != current.handle)):
            execution = current
        elif (execution is not None and execution.state == "ended"
                and current is not None and current.state != "ended"
                and generation_id == session_id
                and any(match.handle == current.handle for match in matches)
                and receipt_owner is None
                and (exported is None or exported.handle == current.handle
                     or inherited_resume)
                and (transcript_owner is None
                     or transcript_owner.handle == current.handle
                     or inherited_resume)):
            execution = current
        if (execution is None and current is not None and current.state != "ended"
                and generation_id == session_id
                and any(match.handle == current.handle for match in matches)
                and receipt_owner is None
                and not self._transcript_excludes_live(
                    session_id, transcript, matches
                )):
            execution = current
        current = self.store.current_execution("cursor", session_id, None)
        resume_stop = (
            description == "stop" and current is not None
            and self._execution_from_receipt(
                self._terminal_receipt_id(
                    session_id, description, generation_id,
                    current.run_generation, payload,
                )
            ) is None
        )
        if (execution is not None
                and execution.state == "ended" and current is not None
                and current.state != "ended"
                and (receipt_owner is None or resume_stop)
                and self.store.native_event(
                    "cursor", self._resume_marker(current)
                ) is not None
                and any(match.handle == current.handle for match in matches)
                and (transcript_owner is None
                     or transcript_owner.handle == current.handle
                     or self._started_without_transcript(current))
                and not (
                    isinstance(transcript, str) and transcript
                    and transcript_owner is not None
                    and transcript_owner.handle == execution.handle
                    and transcript_owner.handle != current.handle
                    and not self._started_without_transcript(current)
                )):
            execution = current
        if execution is None:
            raise BridgeError(
                409, f"cannot correlate {description} to one Cursor generation"
                if matches else
                f"cannot correlate {description} to a captured run generation"
            )
        self._remember_transcript(execution, payload.get("transcript_path"))
        receipt = self._execution_from_receipt(
            self._terminal_receipt_id(
                session_id, description, generation_id,
                execution.run_generation, payload,
            )
        )
        if receipt is not None:
            return receipt
        self._record(
            "cursor", "activity", execution,
            self._terminal_receipt_id(
                session_id, description, generation_id,
                execution.run_generation, payload,
            ),
        )
        if description == "sessionEnd":
            self._mark_scoped_terminal(execution)
        return execution

    def _session_start(self, harness: str, payload: dict) -> AdapterResult:
        session_id, agent_id = self._native(payload)
        if agent_id is not None:
            raise BridgeError(422, "sessionStart cannot identify a subagent")
        documented_session = _bounded(payload.get("session_id"), "session_id")
        if documented_session != session_id:
            raise BridgeError(422, "session_id must match conversation_id")
        if type(payload.get("is_background_agent")) is not bool:
            raise BridgeError(422, "is_background_agent must be a boolean")
        version = _bounded(payload.get("cursor_version"), "cursor_version")
        generation = self._prompt_identifier("cursor", payload)
        checkout = self._cursor_workspace(payload)
        transcript = payload.get("transcript_path")
        current = self.store.current_execution("cursor", session_id, None)
        latest = self._latest_start_execution(session_id, transcript)
        if (latest is not None and latest.state != "ended" and current is not None
                and current.handle == latest.handle):
            matches = self._generation_matches(session_id, generation)
            if matches and all(match.handle != latest.handle for match in matches):
                raise BridgeError(
                    409, "cannot bind a delayed Cursor prompt to an ended generation"
                )
            latest_record = self.store.native_event(
                "cursor", self._latest_start_event_id(session_id, transcript)
            )
            start_id = self._start_event_id(session_id, transcript)
            if (latest_record is not None
                    and isinstance(latest_record.get("result"), dict)
                    and isinstance(latest_record["result"].get("start_id"), str)):
                start_id = latest_record["result"]["start_id"]
            lifecycle = {
                "status": "minted",
                "handle": latest.handle,
                "run_generation": latest.run_generation,
            }
            prior = self.store.native_event("cursor", start_id)
            if (prior is not None and isinstance(prior.get("result"), dict)
                    and prior["result"].get("handle") == latest.handle):
                lifecycle = prior["result"]
            self._record(
                "cursor", "activity", latest,
                self._scoped_prompt_event_id(
                    session_id, generation, latest.run_generation
                ),
            )
            self._remember_latest_start(session_id, transcript, latest, start_id)
            if isinstance(transcript, str) and transcript:
                self._remember_transcript(latest, transcript)
            else:
                self._mark_missing_start_transcript(latest)
            self._mark_session_start(latest)
            self._init_latest_prompt(latest, generation)
            self._ensure_registered(latest)
            return self._start_output("cursor", lifecycle)
        # With no live parent the latest ended start already identifies the
        # predecessor. Keep the full walk for recovery of an interrupted start.
        predecessor_handle = (
            latest.handle if latest is not None and latest.ended
            and (current is None or current.ended) else None
        )
        start_id = self._existing_start_event_id(
            session_id, transcript, predecessor_handle
        )
        seen = set()
        while True:
            prior = self.store.native_event("cursor", start_id)
            if prior is None or prior["result"] is None:
                break
            lifecycle = prior["result"]
            execution = self.store.get_execution(lifecycle["handle"])
            if execution is None:
                raise BridgeError(409, "captured sessionStart generation is unavailable")
            if execution.handle in seen:
                raise BridgeError(409, "captured sessionStart generation is unavailable")
            seen.add(execution.handle)
            if execution.state != "ended":
                matches = self._generation_matches(session_id, generation)
                if (matches and all(match.handle != execution.handle for match in matches)
                        and not self._live_unbound(execution)):
                    raise BridgeError(
                        409, "cannot bind a delayed Cursor prompt to an ended generation"
                    )
                self._record(
                    "cursor", "activity", execution,
                    self._scoped_prompt_event_id(
                        session_id, generation, execution.run_generation
                    ),
                )
                self._remember_latest_start(
                    session_id, transcript, execution, start_id
                )
                if isinstance(transcript, str) and transcript:
                    self._remember_transcript(execution, transcript)
                else:
                    self._mark_missing_start_transcript(execution)
                self._mark_session_start(execution)
                self._init_latest_prompt(execution, generation)
                self._ensure_registered(execution)
                return self._start_output("cursor", {
                    "status": "minted",
                    "handle": execution.handle,
                    "run_generation": execution.run_generation,
                })
            start_id = self._existing_start_event_id(
                session_id, transcript, execution.handle
            )
        if current is not None and current.state != "ended":
            if self.store.native_event(
                    "cursor", self._session_start_marker(current)
            ) is None:
                retry_start_id = start_id
                if self.store.native_event("cursor", retry_start_id) is None:
                    predecessor = (
                        latest if latest is not None and latest.state == "ended"
                        else None
                    )
                    if predecessor is None:
                        predecessor = next(
                            (
                                item for item in self.store.executions_for_native(
                                    "cursor", session_id, None
                                )
                                if item.state == "ended"
                            ),
                            None,
                        )
                    retry_start_id = self._pending_start_event_id(
                        session_id, transcript,
                        None if predecessor is None else predecessor.handle,
                    )
                expected = str(uuid5(
                    OPERATION_NAMESPACE, f"native-handle\0cursor\0{retry_start_id}"
                ))
                receipt_id = self._start_receipt_id_for(
                    session_id, transcript, current
                )
                unbound = (
                    (current.handle == expected or receipt_id is not None)
                    and self.store.native_event(
                        "cursor", self._session_start_marker(current)
                    ) is None
                )
                matches = self._generation_matches(session_id, generation)
                incomplete = (
                    receipt_id is not None
                    and self.store.native_event(
                        "cursor", self._session_start_marker(current)
                    ) is None
                    and self.store.native_event(
                        "cursor", self._resume_marker(current)
                    ) is None
                )
                if receipt_id is not None:
                    start_id = receipt_id
                if (matches and all(match.handle != current.handle for match in matches)
                        and not self._live_unbound(current) and not unbound
                        and not incomplete):
                    raise BridgeError(
                        409, "cannot bind a delayed Cursor prompt to an ended generation"
                    )
                if (not unbound and not incomplete
                        and self._transcript_excludes_live(
                            session_id, transcript, matches
                        )):
                    raise BridgeError(
                        409, "cannot bind a delayed Cursor prompt to an ended generation"
                    )
                owned = self._transcript_owner(session_id, transcript, matches)
                if (not unbound and not incomplete and owned is not None
                        and owned.handle != current.handle):
                    raise BridgeError(
                        409, "cannot bind a delayed Cursor prompt to an ended generation"
                    )
                self._ensure_registered(current)
                self._record(
                    "cursor", "activity", current,
                    self._scoped_prompt_event_id(
                        session_id, generation, current.run_generation
                    ),
                )
                self._remember_latest_start(
                    session_id, transcript, current, start_id
                )
                if isinstance(transcript, str) and transcript:
                    self._remember_transcript(current, transcript)
                else:
                    self._mark_missing_start_transcript(current)
                self._mark_session_start(current)
                self._init_latest_prompt(current, generation)
                return self._start_output("cursor", {
                    "status": "minted",
                    "handle": current.handle,
                    "run_generation": current.run_generation,
                })
            self._ensure_registered(current)
            raise BridgeError(409, "Cursor conversation already has an active work generation")
        if self.store.native_event("cursor", start_id) is None:
            predecessor = latest if latest is not None and latest.state == "ended" else None
            if predecessor is None:
                predecessor = next(
                    (
                        item for item in self.store.executions_for_native(
                            "cursor", session_id, None
                        )
                        if item.state == "ended"
                    ),
                    None,
                )
            current_live = self.store.current_execution("cursor", session_id, None)
            live = current_live is not None and current_live.state != "ended"
            if predecessor is not None:
                existing = [
                    self._start_event_id(
                        session_id, transcript, predecessor.handle
                    )
                ]
                nonce = self._succession_nonce(session_id)
                if nonce is not None:
                    existing.extend(
                        self._start_event_id(
                            session_id, transcript, predecessor.handle, item
                        )
                        for item in range(1, nonce + 1)
                    )
                found, nonce = self._fresh_succession_id(
                    session_id, existing, live
                )
                start_id = found or self._start_event_id(
                    session_id, transcript, predecessor.handle, nonce
                )
            else:
                existing = [self._start_event_id(session_id, transcript)]
                nonce = self._succession_nonce(session_id)
                if nonce is not None:
                    existing.append(
                        self._start_event_id(
                            session_id, transcript, None, nonce
                        )
                    )
                found, nonce = self._fresh_succession_id(
                    session_id, existing, live
                )
                start_id = found or self._start_event_id(
                    session_id, transcript, None, nonce
                )
        try:
            lifecycle = self.ingress.ingest_event("cursor", "start", {
                "native_event_id": start_id,
                "native_session_id": session_id,
                "subagent_id": None,
                "checkout": checkout,
                "lifecycle_capable": qualified_client_version("cursor", version),
            })
        except BridgeError:
            minted = self.store.current_execution("cursor", session_id, None)
            if minted is not None and minted.state != "ended":
                if isinstance(transcript, str) and transcript:
                    self._remember_transcript(minted, transcript)
                else:
                    self._mark_missing_start_transcript(minted)
            raise
        execution = self.store.get_execution(lifecycle["handle"])
        if execution is None:
            raise BridgeError(409, "captured sessionStart generation is unavailable")
        if execution.state == "ended":
            raise BridgeError(409, "captured sessionStart generation has ended")
        self._record(
            "cursor", "activity", execution,
            self._scoped_prompt_event_id(
                session_id, generation, execution.run_generation
            ),
        )
        self._remember_latest_start(session_id, transcript, execution, start_id)
        if isinstance(transcript, str) and transcript:
            self._remember_transcript(execution, transcript)
        else:
            self._mark_missing_start_transcript(execution)
        self._mark_session_start(execution)
        self._init_latest_prompt(execution, generation)
        self._ensure_registered(execution)
        return self._start_output("cursor", lifecycle)

    def _resume_from_prompt(self, session_id: str, generation: str,
                            payload: dict) -> Execution:
        checkout = self._cursor_workspace(payload)
        version = _bounded(payload.get("cursor_version"), "cursor_version")
        predecessor = next(
            (
                item.handle for item in self.store.executions_for_native(
                    "cursor", session_id, None
                )
                if item.state == "ended"
            ),
            None,
        )
        current_live = self.store.current_execution("cursor", session_id, None)
        live = current_live is not None and current_live.state != "ended"
        existing = [_event_id(
            "prompt-revive", "cursor", session_id, generation, predecessor
        )]
        nonce = self._succession_nonce(session_id)
        if nonce is not None:
            existing.extend(
                _event_id(
                    "prompt-revive", "cursor", session_id, generation,
                    predecessor, str(item),
                )
                for item in range(1, nonce + 1)
            )
        found, nonce = self._fresh_succession_id(session_id, existing, live)
        start_id = found or _event_id(
            "prompt-revive", "cursor", session_id, generation, predecessor,
            str(nonce),
        )
        transcript = payload.get("transcript_path")
        try:
            lifecycle = self.ingress.ingest_event("cursor", "resume", {
                "native_event_id": start_id,
                "native_session_id": session_id,
                "subagent_id": None,
                "checkout": checkout,
                "lifecycle_capable": qualified_client_version("cursor", version),
            })
        except BridgeError:
            minted = self.store.current_execution("cursor", session_id, None)
            if minted is not None and minted.state != "ended":
                self._mark_resume_mint(minted, generation, transcript)
            raise
        execution = self.store.get_execution(lifecycle["handle"])
        if execution is None:
            raise BridgeError(409, "captured sessionStart generation is unavailable")
        self._mark_resume_mint(execution, generation, transcript)
        if execution.state == "ended":
            start_id = _event_id(
                "prompt-revive", "cursor", session_id, generation, execution.handle
            )
            try:
                lifecycle = self.ingress.ingest_event("cursor", "resume", {
                    "native_event_id": start_id,
                    "native_session_id": session_id,
                    "subagent_id": None,
                    "checkout": checkout,
                    "lifecycle_capable": qualified_client_version("cursor", version),
                })
            except BridgeError:
                minted = self.store.current_execution("cursor", session_id, None)
                if minted is not None and minted.state != "ended":
                    self._mark_resume_mint(minted, generation, transcript)
                raise
            execution = self.store.get_execution(lifecycle["handle"])
            if execution is None or execution.state == "ended":
                raise BridgeError(409, "captured sessionStart generation has ended")
            self._mark_resume_mint(execution, generation, transcript)
        self._remember_latest_start(
            session_id, payload.get("transcript_path"), execution,
            start_id,
        )
        transcript = payload.get("transcript_path")
        if isinstance(transcript, str) and transcript:
            self._remember_transcript(execution, transcript)
        else:
            self._mark_missing_start_transcript(execution)
        self._record(
            "cursor", "activity", execution,
            self._scoped_prompt_event_id(
                session_id, session_id, execution.run_generation
            ),
        )
        self._mark_resume(execution)
        self._ensure_registered(execution)
        return execution

    def _recover_prompt_resume(self, session_id: str, generation: str,
                               payload: dict, execution: Execution) -> Execution:
        self._mark_resume_mint(
            execution, generation, payload.get("transcript_path")
        )
        self._ensure_registered(execution)
        transcript = payload.get("transcript_path")
        start_id = _event_id(
            "prompt-revive", "cursor", session_id, generation, execution.handle
        )
        self._remember_latest_start(session_id, transcript, execution, start_id)
        if isinstance(transcript, str) and transcript:
            self._remember_transcript(execution, transcript)
        else:
            self._mark_missing_start_transcript(execution)
        self._record(
            "cursor", "activity", execution,
            self._scoped_prompt_event_id(
                session_id, session_id, execution.run_generation
            ),
        )
        self._mark_resume(execution)
        self._refresh_cli_binding(execution, session_id)
        return execution

    def _prompt(self, harness: str, payload: dict) -> AdapterResult:
        session_id, agent_id = self._native(payload)
        generation = self._prompt_identifier("cursor", payload)
        revived = False
        if agent_id is None:
            exported = self._cursor_exported_handle(payload, session_id)
            current = self.store.current_execution("cursor", session_id, None)
            matches = self._generation_matches(session_id, generation)
            transcript_owner = self._transcript_owner(
                session_id, payload.get("transcript_path"),
                matches or self.store.executions_for_native(
                    "cursor", session_id, None
                ),
            )
            if (exported is not None and exported.state == "ended"
                    and any(match.handle == exported.handle for match in matches)):
                if (current is not None and current.state != "ended"
                        and transcript_owner is not None
                        and transcript_owner.handle == current.handle):
                    execution = current
                else:
                    raise BridgeError(
                        409, "cannot bind a delayed Cursor prompt to an ended generation"
                    )
            elif (exported is not None and exported.state != "ended"
                    and self._cursor_handle_consistent(
                        exported, session_id, generation
                    )):
                execution = exported
            elif current is None or current.state == "ended":
                if matches:
                    raise BridgeError(
                        409, "cannot bind a delayed Cursor prompt to an ended generation"
                    )
                execution = self._resume_from_prompt(session_id, generation, payload)
                revived = True
            else:
                execution = current
                if (self.store.native_event("cursor", self._resume_marker(current)) is None
                        and self.store.native_event(
                            "cursor", self._session_start_marker(current)
                        ) is None
                        and self._interrupted_prompt_resume(
                            session_id, generation, current,
                            payload.get("transcript_path"))):
                    execution = self._recover_prompt_resume(
                        session_id, generation, payload, current
                    )
                    revived = True
                elif (self._live_unbound(current)
                        or (
                            self.store.native_event(
                                "cursor", self._session_start_marker(current)
                            ) is None
                            and self.store.native_event(
                                "cursor", self._resume_marker(current)
                            ) is None
                        )):
                    matches = self._generation_matches(session_id, generation)
                    known = self._known_transcript(current)
                    incoming_transcript = payload.get("transcript_path")
                    if (matches
                            and all(match.handle != current.handle for match in matches)
                            and not self._live_unbound(current)
                            and not (
                                isinstance(known, str) and known
                                and known == incoming_transcript
                            )):
                        raise BridgeError(
                            409, "cannot bind a delayed Cursor prompt to an ended generation"
                        )
                    transcript = payload.get("transcript_path")
                    start_id = (
                        self._start_receipt_id_for(session_id, transcript, current)
                        or self._start_event_id(session_id, transcript)
                    )
                    seen = set()
                    while True:
                        prior = self.store.native_event("cursor", start_id)
                        if prior is None or prior.get("result") is None:
                            break
                        owner = self.store.get_execution(prior["result"].get("handle"))
                        if owner is None or owner.handle in seen:
                            break
                        seen.add(owner.handle)
                        if owner.handle == current.handle:
                            self._ensure_registered(current)
                            self._record(
                                "cursor", "activity", current,
                                self._scoped_prompt_event_id(
                                    session_id, generation, current.run_generation
                                ),
                            )
                            self._record(
                                "cursor", "activity", current,
                                self._scoped_prompt_event_id(
                                    session_id, session_id, current.run_generation
                                ),
                            )
                            self._remember_latest_start(
                                session_id, transcript, current, start_id
                            )
                            if isinstance(transcript, str) and transcript:
                                self._remember_transcript(current, transcript)
                            else:
                                self._mark_missing_start_transcript(current)
                            self._mark_session_start(current)
                            self._init_latest_prompt(current, generation)
                            break
                        if owner.state != "ended":
                            break
                        start_id = self._start_event_id(
                            session_id, transcript, owner.handle
                        )
                incomplete_start = (
                    current.work_session_id is None
                    and not self.store.has_pending_register(current.handle)
                    and self.store.native_event(
                        "cursor", self._session_start_marker(current)
                    ) is None
                    and self.store.native_event(
                        "cursor", self._resume_marker(current)
                    ) is None
                )
                if incomplete_start:
                    if self._interrupted_prompt_resume(
                            session_id, generation, current,
                            payload.get("transcript_path")):
                        execution = self._recover_prompt_resume(
                            session_id, generation, payload, current
                        )
                        revived = True
                    else:
                        matches = self._generation_matches(session_id, generation)
                        transcript_owner = self._transcript_owner(
                            session_id, payload.get("transcript_path"),
                            matches or self.store.executions_for_native(
                                "cursor", session_id, None
                            ),
                        )
                        known = self._known_transcript(current)
                        incoming_transcript = payload.get("transcript_path")
                        if (isinstance(known, str) and known
                                and isinstance(incoming_transcript, str)
                                and incoming_transcript
                                and incoming_transcript != known):
                            raise BridgeError(
                                409, "cannot bind a delayed Cursor prompt to an ended generation"
                            )
                        if (transcript_owner is not None
                                and transcript_owner.handle != current.handle
                                and transcript_owner.state == "ended"
                                and known != incoming_transcript):
                            raise BridgeError(
                                409, "cannot bind a delayed Cursor prompt to an ended generation"
                            )
                        self._ensure_registered(current)
                        self._record(
                            "cursor", "activity", current,
                            self._scoped_prompt_event_id(
                                session_id, generation, current.run_generation
                            ),
                        )
                        self._record(
                            "cursor", "activity", current,
                            self._scoped_prompt_event_id(
                                session_id, session_id, current.run_generation
                            ),
                        )
                        transcript = payload.get("transcript_path")
                        start_id = self._start_event_id(session_id, transcript)
                        predecessor = next(
                            (
                                item.handle for item in self.store.executions_for_native(
                                    "cursor", session_id, None
                                )
                                if item.state == "ended"
                            ),
                            None,
                        )
                        if predecessor is not None:
                            start_id = self._start_event_id(
                                session_id, transcript, predecessor
                            )
                        self._remember_latest_start(
                            session_id, transcript, current, start_id
                        )
                        if isinstance(transcript, str) and transcript:
                            self._remember_transcript(current, transcript)
                        else:
                            self._mark_missing_start_transcript(current)
                        self._mark_session_start(current)
            matches = self._generation_matches(session_id, generation)
            retained = self.store.executions_for_native("cursor", session_id, None)
            learning_transcript = (
                execution.state != "ended"
                and self._started_without_transcript(execution)
                and (
                    exported is None
                    or exported.handle == execution.handle
                    or exported.state == "ended"
                )
            )
            if (not learning_transcript
                    and not matches
                    and self._transcript_owner(
                        session_id, payload.get("transcript_path"), retained
                    ) is not None
                    and self._transcript_owner(
                        session_id, payload.get("transcript_path"), retained
                    ).handle != execution.handle):
                raise BridgeError(409, "cannot bind a delayed Cursor prompt to an ended generation")
            if (not learning_transcript
                    and self._transcript_excludes_live(
                        session_id, payload.get("transcript_path"),
                        matches or retained)):
                raise BridgeError(409, "cannot bind a delayed Cursor prompt to an ended generation")
            if (len(matches) == 1 and matches[0].handle != execution.handle
                    and not self._live_unbound(execution)):
                raise BridgeError(409, "cannot bind a delayed Cursor prompt to an ended generation")
            owned_here = any(match.handle == execution.handle for match in matches)
            owned_elsewhere = any(match.handle != execution.handle for match in matches)
            if owned_elsewhere and not owned_here and not self._live_unbound(execution):
                raise BridgeError(409, "cannot bind a delayed Cursor prompt to an ended generation")
            event_id = self._scoped_prompt_event_id(
                session_id, generation, execution.run_generation
            )
        else:
            execution = self._cursor_child_execution(
                session_id, agent_id, generation, payload, "beforeSubmitPrompt"
            )
            event_id = self._scoped_prompt_event_id(
                session_id, generation, execution.run_generation
            )
        submit_id = (
            self._prompt_submit_event_id(
                session_id, generation, execution.run_generation
            ) if agent_id is None else event_id
        )
        replayed_prompt = self.store.native_event("cursor", submit_id) is not None
        self._remember_transcript(execution, payload.get("transcript_path"))
        if agent_id is None and not replayed_prompt:
            self._remember_latest_prompt(execution, generation)
            self._refresh_cli_binding(execution, session_id)
            if self.store.native_event(
                    "cursor", self._resume_marker(execution)
            ) is not None:
                self._mark_resume(execution)
        lifecycle = self._record("cursor", "activity", execution, event_id)
        if agent_id is None and not replayed_prompt:
            self._record("cursor", "activity", execution, submit_id)
        if not replayed_prompt:
            self.ingress.settle_turn(execution.handle)
        # Delivery may fail even after the submit receipt was committed.
        # Repeat the original resume output without settling the turn twice.
        if agent_id is None and not revived:
            revived = self._is_resume_prompt(
                execution, generation, payload.get("transcript_path")
            )
        output = {
            "additional_context": (
                _context(self.instructions_provider("cursor"), execution.handle)
                if revived else f"Kanban work handle: {execution.handle}"
            ),
        }
        if revived:
            output["env"] = {"KANBAN_WORK_HANDLE": execution.handle}
        return AdapterResult(output, lifecycle)

    def _execution_for_tool(self, harness: str, payload: dict) -> Execution:
        session_id, agent_id = self._native(payload)
        generation = self._prompt_identifier("cursor", payload)
        if agent_id is None:
            return self._cursor_parent_execution(
                session_id, generation, "PreToolUse",
                transcript_path=payload.get("transcript_path"),
                recover_incomplete=True, payload=payload,
            )
        return self._cursor_child_execution(
            session_id, agent_id, generation, payload, "PreToolUse"
        )

    def _cursor_child_execution(self, session_id: str, agent_id: str,
                                generation: str, payload: dict,
                                description: str) -> Execution:
        parent = self._child_parent("cursor", session_id, generation, payload)
        record = self.store.native_event(
            "cursor",
            self._child_start_event_id(
                "cursor", session_id, agent_id, generation, parent.run_generation
            ),
        )
        if record is None or not isinstance(record.get("result"), dict):
            raise BridgeError(
                409, f"cannot correlate {description} to an original child generation"
            )
        handle = record["result"].get("handle")
        child_generation = record["result"].get("run_generation")
        execution = self.store.get_execution(handle) if isinstance(handle, str) else None
        if execution is None or execution.run_generation != child_generation:
            raise BridgeError(
                409, f"captured {description} child generation is unavailable"
            )
        if execution.state == "ended":
            raise BridgeError(
                409, f"captured {description} child generation has ended"
            )
        return execution

    def _execution_for_prompt(self, harness: str, payload: dict,
                              description: str) -> tuple[Execution, str]:
        session_id, agent_id = self._native(payload)
        generation = self._prompt_identifier("cursor", payload)
        if agent_id is None:
            execution = self._cursor_terminal_execution(
                session_id, generation, payload, description,
            )
            prompt_id = generation
            if generation == session_id:
                latest = self._latest_prompt_generation(execution)
                if latest is not None:
                    prompt_id = latest
            return execution, prompt_id
        try:
            return (
                self._cursor_child_execution(
                    session_id, agent_id, generation, payload, description
                ),
                generation,
            )
        except BridgeError as error:
            if "has ended" in error.message:
                raise
            event_id = self._prompt_event_id(
                "cursor", session_id, agent_id, generation
            )
            if self.store.native_event("cursor", event_id) is None:
                raise
            execution = self._execution_from_record(
                "cursor", event_id, description
            )
            if execution.state == "ended":
                raise BridgeError(
                    409, f"captured {description} child generation has ended"
                )
            return execution, generation

    def _child_parent(self, harness: str, session_id: str,
                      correlation_id: str, payload: dict | None = None) -> Execution:
        transcript_path = None if payload is None else payload.get("transcript_path")
        agent_id = None if payload is None else payload.get("subagent_id")
        if isinstance(agent_id, str) and agent_id:
            found = []
            retained = self.store.executions_for_native("cursor", session_id, None)
            for candidate in retained:
                event_id = self._child_start_event_id(
                    "cursor", session_id, agent_id, correlation_id,
                    candidate.run_generation,
                )
                if self.store.native_event("cursor", event_id) is not None:
                    found.append(candidate)
            if len(found) == 1:
                if found[0].state != "ended":
                    exported = (
                        self._cursor_exported_handle(payload, session_id)
                        if payload is not None else None
                    )
                    hits = self._transcript_matches(
                        session_id, transcript_path, retained
                    )
                    # Several ended parents can share the same transcript.
                    # None of their events can belong to this live child.
                    if hits and all(hit.handle != found[0].handle for hit in hits):
                        raise BridgeError(
                            409, "cannot correlate subagentStart to an active parent generation"
                        )
                    if exported is not None and exported.state == "ended":
                        matches = self._generation_matches(session_id, correlation_id)
                        # A restart or resume can inherit the previous handle.
                        # Require independent evidence for the live parent.
                        if not self._child_parent_generation_matches(
                                found[0], matches, unique_transcript=len(hits) == 1):
                            raise BridgeError(
                                409, "cannot correlate subagentStart to an active parent generation"
                            )
                    return found[0]
                current = self.store.current_execution("cursor", session_id, None)
                live_receipt = None
                if current is not None and current.state != "ended":
                    live_receipt = self.store.native_event(
                        "cursor",
                        self._child_start_event_id(
                            "cursor", session_id, agent_id, correlation_id,
                            current.run_generation,
                        ),
                    )
                if live_receipt is None:
                    parent = self._cursor_parent_execution(
                        session_id, correlation_id, "subagentStart",
                        transcript_path=transcript_path,
                        recover_incomplete=True, payload=payload,
                    )
                    exported = (
                        self._cursor_exported_handle(payload, session_id)
                        if payload is not None else None
                    )
                    matches = self._generation_matches(session_id, correlation_id)
                    owner = self._transcript_owner(
                        session_id, transcript_path, matches
                    )
                    if (parent.state != "ended"
                            and parent.handle != found[0].handle
                            and (
                                (exported is not None
                                 and exported.handle == parent.handle)
                                or (owner is not None
                                    and owner.handle == parent.handle)
                            )):
                        return parent
                    raise BridgeError(
                        409, "cannot correlate subagentStart to an active parent generation"
                    )
                return current
            if len(found) > 1:
                parent = self._cursor_parent_execution(
                    session_id, correlation_id, "subagentStart",
                    transcript_path=transcript_path, recover_incomplete=True,
                    payload=payload,
                )
                if parent.state == "ended":
                    raise BridgeError(
                        409, "cannot correlate subagentStart to an active parent generation"
                    )
                live_receipt = self.store.native_event(
                    "cursor",
                    self._child_start_event_id(
                        "cursor", session_id, agent_id, correlation_id,
                        parent.run_generation,
                    ),
                )
                if live_receipt is not None:
                    return parent
                exported = (
                    self._cursor_exported_handle(payload, session_id)
                    if payload is not None else None
                )
                matches = self._generation_matches(session_id, correlation_id)
                owner = self._transcript_owner(
                    session_id, transcript_path, matches
                )
                if ((exported is not None and exported.handle == parent.handle)
                        or (owner is not None and owner.handle == parent.handle)):
                    return parent
                raise BridgeError(
                    409, "cannot correlate subagentStart to an active parent generation"
                )
        parent = self._cursor_parent_execution(
            session_id, correlation_id, "subagentStart",
            transcript_path=transcript_path, recover_incomplete=True,
            payload=payload,
        )
        if parent.state == "ended":
            raise BridgeError(409, "cannot correlate subagentStart to an active parent generation")
        return parent

    def _subagent_start(self, harness: str, payload: dict) -> AdapterResult:
        if payload.get("parent_conversation_id") != payload.get("conversation_id"):
            raise BridgeError(422, "parent_conversation_id must match conversation_id")
        return super()._subagent_start("cursor", payload)

    def _subagent_output(self, harness: str, lifecycle: dict) -> AdapterResult:
        return AdapterResult({
            "permission": "allow",
            "additional_context": _context(self.instructions_provider("cursor"), lifecycle["handle"]),
        }, lifecycle)

    def _subagent_stop(self, harness: str, payload: dict) -> AdapterResult:
        # Cursor's documented event has no subagent_id. Summaries, task text,
        # status and transcript paths are not stable identities, so the child
        # stays live; it holds the parent's Stop for SUPERVISOR_MAX_AGE at most.
        return AdapterResult({}, {"status": "unsupported_child_correlation"})

    def _precompact(self, payload: dict) -> AdapterResult:
        session_id, agent_id = self._native(payload)
        generation = self._prompt_identifier("cursor", payload)
        if agent_id is None:
            execution = self._cursor_parent_execution(
                session_id, generation, "preCompact",
                transcript_path=payload.get("transcript_path"),
                recover_incomplete=True, payload=payload,
            )
        else:
            try:
                execution = self._cursor_child_execution(
                    session_id, agent_id, generation, payload, "preCompact"
                )
            except BridgeError as error:
                if "has ended" in error.message:
                    return AdapterResult({}, {
                        "status": "dropped_ended_generation",
                    })
                return AdapterResult({}, {
                    "status": "dropped_old_generation",
                })
        lifecycle = self._record(
            "cursor", "activity", execution,
            _event_id("precompact", "cursor", session_id, agent_id, generation,
                      execution.run_generation, payload.get("trigger")),
        )
        return AdapterResult({}, lifecycle)

    def _session_end(self, harness: str, payload: dict) -> AdapterResult:
        session_id, agent_id = self._native(payload)
        if agent_id is not None:
            raise BridgeError(422, "sessionEnd cannot identify a subagent")
        documented_session = _bounded(payload.get("session_id"), "session_id")
        if documented_session != session_id:
            raise BridgeError(422, "session_id must match conversation_id")
        generation = self._prompt_identifier("cursor", payload)
        execution = self._cursor_terminal_execution(
            session_id, generation, payload, "sessionEnd"
        )
        for child in self.store.active_child_executions("cursor", session_id):
            if child.subagent_id is None:
                continue
            child_start = self._child_start_event_id(
                "cursor", session_id, child.subagent_id, generation,
                execution.run_generation,
            )
            record = self.store.native_event("cursor", child_start)
            parent_bind = self.store.native_event(
                "cursor",
                _event_id(
                    "child-parent", "cursor", child.handle,
                    execution.run_generation,
                ),
            )
            result = None if record is None else record.get("result")
            bound = parent_bind is not None
            if (not bound and (
                    not isinstance(result, dict)
                    or result.get("handle") != child.handle
                    or result.get("run_generation") != child.run_generation)):
                continue
            self._record(
                "cursor", "end", child,
                _event_id("session-end-child", "cursor", session_id, generation,
                          child.subagent_id, child.run_generation,
                          payload.get("reason"), payload.get("transcript_path")),
            )
        if execution.state == "ended":
            return AdapterResult({}, {
                "status": "dropped_old_generation", "handle": execution.handle,
                "run_generation": execution.run_generation,
            })
        lifecycle = self._record(
            "cursor", "end", execution,
            _event_id("session-end", "cursor", session_id, generation,
                      execution.run_generation, payload.get("reason"),
                      payload.get("transcript_path")),
        )
        return AdapterResult({}, lifecycle)

    def adapt(self, event_name: str, payload: dict) -> AdapterResult:
        self._validate_event("cursor", event_name, payload)
        if event_name == "sessionStart":
            return self._session_start("cursor", payload)
        if event_name == "subagentStart":
            return self._subagent_start("cursor", payload)
        if event_name == "subagentStop":
            return self._subagent_stop("cursor", payload)
        if event_name == "beforeSubmitPrompt":
            return self._prompt("cursor", payload)
        if event_name == "preToolUse":
            return self._tool_start("cursor", payload)
        if event_name in {"postToolUse", "postToolUseFailure"}:
            mapped = "PostToolUse" if event_name == "postToolUse" else "PostToolUseFailure"
            return self._tool_finish("cursor", mapped, payload)
        if event_name == "preCompact":
            return self._precompact(payload)
        if event_name == "stop":
            return self._stop("cursor", "stop", payload)
        if event_name == "sessionEnd":
            return self._session_end("cursor", payload)
        raise BridgeError(422, f"unsupported cursor hook event {event_name!r}")


def adapt_cursor(event_name: str, payload: dict) -> AdapterResult:
    store = Store()
    try:
        executable = Path(__file__).resolve().parents[2] / "bin" / "kanban-work"

        def start_supervisor(handle: str, native_call_id: str):
            try:
                subprocess.Popen(
                    [sys.executable, str(executable), "supervise", handle, native_call_id],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True,
                )
            except OSError:
                return

        ingress = EventIngestor(store, start_supervisor=start_supervisor)
        return CursorAdapter(store, ingress).adapt(event_name, payload)
    finally:
        store.close()


class OpenCodeAdapter:
    """Translate OpenCode's plugin contract into shared lifecycle events."""

    EVENTS = frozenset({
        "session.created", "session.compacted", "session.idle", "session.deleted",
        "session.error", "tool.execute.before", "tool.execute.after", "system.transform",
    })

    def __init__(self, store: Store | None = None, ingress: EventIngestor | None = None, *,
                 now: Callable[[], datetime] | None = None):
        self.store = store or Store()
        self.now = now or (lambda: datetime.now(UTC))
        self.ingress = ingress or EventIngestor(self.store, now=self.now)

    @staticmethod
    def _validate_event(event_name: str, payload: dict):
        if event_name not in OpenCodeAdapter.EVENTS:
            raise BridgeError(422, f"unsupported opencode plugin event {event_name!r}")
        if not isinstance(payload, dict):
            raise BridgeError(422, "native plugin payload must be an object")
        _bounded(payload.get("instanceID"), "instanceID")

    @staticmethod
    def _directory(payload: dict) -> str:
        directory = payload.get("directory")
        if not isinstance(directory, str) or not os.path.isabs(directory):
            raise BridgeError(422, "OpenCode directory must be an absolute path")
        return directory

    @staticmethod
    def _version(payload: dict) -> str | None:
        return _bounded(payload.get("clientVersion"), "clientVersion", optional=True)

    @staticmethod
    def _parent(payload: dict) -> str | None:
        return _bounded(payload.get("parentSessionID"), "parentSessionID", optional=True)

    @staticmethod
    def _instance(payload: dict) -> str:
        return _bounded(payload.get("instanceID"), "instanceID")

    @staticmethod
    def _parent_start_id(session_id: str, instance_id: str, *, observed: bool = False) -> str:
        kind = "session-first-observed" if observed else "session-created"
        return _event_id(kind, "opencode", instance_id, session_id)

    @staticmethod
    def _child_start_id(session_id: str, parent_session_id: str,
                        parent: Execution, instance_id: str) -> str:
        return _event_id(
            "session-created", "opencode", instance_id, session_id, parent_session_id,
            parent.handle, parent.run_generation,
        )

    def _execution_from_start_id(self, event_id: str) -> tuple[Execution, dict] | None:
        record = self.store.native_event("opencode", event_id)
        if record is None or not isinstance(record.get("result"), dict):
            return None
        result = record["result"]
        handle = result.get("handle")
        generation = result.get("run_generation")
        execution = self.store.get_execution(handle) if isinstance(handle, str) else None
        if execution is None or execution.run_generation != generation:
            raise BridgeError(409, "captured OpenCode session generation is unavailable")
        return execution, result

    def _known_parent(self, session_id: str,
                      instance_id: str) -> tuple[Execution, dict] | None:
        created = self._execution_from_start_id(
            self._parent_start_id(session_id, instance_id)
        )
        observed = self._execution_from_start_id(
            self._parent_start_id(session_id, instance_id, observed=True)
        )
        if created is not None and observed is not None and created[0].handle != observed[0].handle:
            raise BridgeError(409, "OpenCode session has ambiguous captured generations")
        return created or observed

    def _session_execution(self, payload: dict, description: str) -> tuple[Execution, dict]:
        session_id = _bounded(payload.get("sessionID"), "sessionID")
        instance_id = self._instance(payload)
        parent_id = self._parent(payload)
        if parent_id is None:
            known = self._known_parent(session_id, instance_id)
        else:
            parent = self._known_parent(parent_id, instance_id)
            if parent is None:
                raise BridgeError(409, f"cannot correlate {description} to a captured parent")
            known = self._execution_from_start_id(
                self._child_start_id(session_id, parent_id, parent[0], instance_id)
            )
        if known is None:
            raise BridgeError(409, f"cannot correlate {description} to a captured run generation")
        return known

    def _first_observed(self, payload: dict) -> tuple[Execution, dict]:
        session_id = _bounded(payload.get("sessionID"), "sessionID")
        instance_id = self._instance(payload)
        known = self._known_parent(session_id, instance_id)
        if known is not None:
            return known
        lifecycle = self.ingress.ingest_event("opencode", "start", {
            "native_event_id": self._parent_start_id(
                session_id, instance_id, observed=True
            ),
            "native_session_id": session_id,
            "subagent_id": None,
            "checkout": self._directory(payload),
            "lifecycle_capable": qualified_client_version("opencode", self._version(payload)),
        })
        execution = self.store.get_execution(lifecycle["handle"])
        if execution is None:
            raise BridgeError(409, "captured OpenCode session generation is unavailable")
        return execution, lifecycle

    def _session_or_observe(self, payload: dict, description: str) -> tuple[Execution, dict]:
        try:
            return self._session_execution(payload, description)
        except BridgeError as error:
            if error.code != 409 or self._parent(payload) is not None:
                raise
            return self._first_observed(payload)

    def _record(self, event_name: str, execution: Execution, event_id: str, *,
                native_call_id: str | None = None) -> dict:
        value = {
            "native_event_id": event_id,
            "handle": execution.handle,
            "run_generation": execution.run_generation,
        }
        if native_call_id is not None:
            value["native_call_id"] = native_call_id
        return self.ingress.ingest_event("opencode", event_name, value)

    @staticmethod
    def _identity_output(execution: Execution) -> dict:
        return {"handle": execution.handle}

    def _session_created(self, payload: dict) -> AdapterResult:
        session_id = _bounded(payload.get("sessionID"), "sessionID")
        instance_id = self._instance(payload)
        info = payload.get("info")
        if not isinstance(info, dict):
            raise BridgeError(422, "session.created info must be an object")
        if _bounded(info.get("id"), "info.id") != session_id:
            raise BridgeError(422, "session.created info.id must match sessionID")
        checkout = info.get("directory")
        if not isinstance(checkout, str) or not os.path.isabs(checkout):
            raise BridgeError(422, "session.created info.directory must be an absolute path")
        version = self._version(payload)
        parent_id = _bounded(info.get("parentID"), "info.parentID", optional=True)

        if parent_id is None:
            known = self._known_parent(session_id, instance_id)
            if known is not None:
                execution, lifecycle = known
                if execution.subagent_id is not None:
                    raise BridgeError(409, "captured OpenCode session identity changed")
                return AdapterResult(self._identity_output(execution), lifecycle)
            start_id = self._parent_start_id(session_id, instance_id)
            lifecycle_capable = qualified_client_version("opencode", version)
            native_session_id = session_id
            subagent_id = None
        else:
            parent = self._known_parent(parent_id, instance_id)
            if parent is None or parent[0].state == "ended":
                raise BridgeError(409, "cannot correlate child session to an active parent")
            start_id = self._child_start_id(
                session_id, parent_id, parent[0], instance_id
            )
            known = self._execution_from_start_id(start_id)
            if known is not None:
                execution, lifecycle = known
                return AdapterResult(self._identity_output(execution), lifecycle)
            lifecycle_capable = parent[0].lifecycle_capable
            native_session_id = parent_id
            subagent_id = session_id

        lifecycle = self.ingress.ingest_event("opencode", "start", {
            "native_event_id": start_id,
            "native_session_id": native_session_id,
            "subagent_id": subagent_id,
            "checkout": checkout,
            "lifecycle_capable": lifecycle_capable,
        })
        execution = self.store.get_execution(lifecycle["handle"])
        if execution is None:
            raise BridgeError(409, "captured OpenCode session generation is unavailable")
        return AdapterResult(self._identity_output(execution), lifecycle)

    def _activity(self, event_name: str, payload: dict) -> AdapterResult:
        execution, _ = self._session_or_observe(payload, event_name)
        event_id = _bounded(payload.get("eventID"), "eventID")
        instance_id = self._instance(payload)
        normalized = "compaction" if event_name == "session.compacted" else "activity"
        lifecycle = self._record(
            normalized, execution,
            _event_id(event_name, "opencode", instance_id,
                      payload.get("sessionID"), event_id),
        )
        return AdapterResult({}, lifecycle)

    def _stop_candidate(self, event_name: str, payload: dict) -> AdapterResult:
        execution, _ = self._session_or_observe(payload, event_name)
        event_id = _bounded(payload.get("eventID"), "eventID")
        instance_id = self._instance(payload)
        active_children = []
        since = self.now() - SUPERVISOR_MAX_AGE
        for child in self.store.active_child_executions(
                "opencode", payload["sessionID"], since):
            if child.subagent_id is None:
                continue
            captured = self._execution_from_start_id(self._child_start_id(
                child.subagent_id, payload["sessionID"], execution, instance_id
            ))
            if captured is not None and captured[0].handle == child.handle:
                active_children.append(child)
        if (self.store.has_active_tool_operations(
                    execution.handle, execution.run_generation, since)
                or active_children):
            return AdapterResult({}, {
                "status": "deferred_active_work", "handle": execution.handle,
                "run_generation": execution.run_generation,
            })
        lifecycle = self._record(
            "stop", execution,
            _event_id(event_name, "opencode", instance_id,
                      payload.get("sessionID"), event_id),
        )
        return AdapterResult({}, lifecycle)

    def _session_error(self, payload: dict) -> AdapterResult:
        if payload.get("sessionID") is None:
            return AdapterResult({}, {"status": "ignored_missing_identity"})
        return self._stop_candidate("session.error", payload)

    def _session_deleted(self, payload: dict) -> AdapterResult:
        session_id = _bounded(payload.get("sessionID"), "sessionID")
        info = payload.get("info")
        if not isinstance(info, dict) or info.get("id") != session_id:
            raise BridgeError(422, "session.deleted info.id must match sessionID")
        parent_id = _bounded(info.get("parentID"), "info.parentID", optional=True)
        instance_id = self._instance(payload)
        lookup = dict(payload)
        lookup["parentSessionID"] = parent_id
        execution, _ = self._session_execution(lookup, "session.deleted")
        event_id = _bounded(payload.get("eventID"), "eventID")

        if parent_id is None:
            for child in self.store.active_child_executions("opencode", session_id):
                if child.subagent_id is None:
                    continue
                child_start = self._child_start_id(
                    child.subagent_id, session_id, execution, instance_id
                )
                captured = self._execution_from_start_id(child_start)
                if captured is None or captured[0].handle != child.handle:
                    continue
                self._record(
                    "end", child,
                    _event_id("session.deleted-child", "opencode", instance_id, session_id,
                              execution.run_generation, child.subagent_id,
                              child.run_generation, event_id),
                )
        lifecycle = self._record(
            "end", execution,
            _event_id("session.deleted", "opencode", instance_id, session_id,
                      execution.run_generation, event_id),
        )
        return AdapterResult({}, lifecycle)

    @staticmethod
    def _tool_start_id(instance_id: str, session_id: str,
                       call_id: str, tool_name: str) -> str:
        return _event_id(
            "tool-start", "opencode", instance_id, session_id, call_id, tool_name
        )

    def _tool_before(self, payload: dict) -> AdapterResult:
        tool_name = _bounded(payload.get("tool"), "tool")
        session_id = payload.get("sessionID")
        call_id = payload.get("callID")
        if not isinstance(session_id, str) or not session_id.strip() or not isinstance(
            call_id, str
        ) or not call_id.strip():
            return AdapterResult({})
        session_id = _bounded(session_id, "sessionID")
        call_id = _bounded(call_id, "callID")
        instance_id = self._instance(payload)
        execution, _ = self._session_or_observe(payload, "tool.execute.before")
        if tool_name == OPENCODE_CLAIM_TOOL and not self.ingress.settle_turn(execution.handle):
            raise BridgeError(503, UNSETTLED_STOP)
        lifecycle = self._record(
            "tool_start", execution,
            self._tool_start_id(instance_id, session_id, call_id, tool_name),
            native_call_id=call_id,
        )
        return AdapterResult({}, lifecycle)

    def _tool_after(self, payload: dict) -> AdapterResult:
        tool_name = _bounded(payload.get("tool"), "tool")
        session_id = _bounded(payload.get("sessionID"), "sessionID")
        call_id = _bounded(payload.get("callID"), "callID")
        instance_id = self._instance(payload)
        start_id = self._tool_start_id(instance_id, session_id, call_id, tool_name)
        record = self.store.native_event("opencode", start_id)
        if record is None or not record.get("handle") or not record.get("run_generation"):
            raise BridgeError(
                409, "cannot correlate tool.execute.after to the original tool call"
            )
        execution = self.store.get_execution(record["handle"])
        if execution is None or execution.run_generation != record["run_generation"]:
            raise BridgeError(409, "captured tool.execute.after generation is unavailable")
        lifecycle = self._record(
            "tool_success", execution,
            _event_id("tool-success", "opencode", instance_id,
                      session_id, call_id, tool_name,
                      execution.run_generation),
            native_call_id=call_id,
        )
        return AdapterResult({}, lifecycle)

    def _system_transform(self, payload: dict) -> AdapterResult:
        # Every model request passes here, so it is the turn start: settle
        # the previous turn's Stop before the model can claim anything.
        execution, lifecycle = self._session_or_observe(payload, "system.transform")
        self.ingress.settle_turn(execution.handle)
        return AdapterResult(self._identity_output(execution), lifecycle)

    def adapt(self, event_name: str, payload: dict) -> AdapterResult:
        self._validate_event(event_name, payload)
        if event_name == "session.created":
            return self._session_created(payload)
        if event_name == "session.compacted":
            return self._activity(event_name, payload)
        if event_name == "session.idle":
            return self._stop_candidate(event_name, payload)
        if event_name == "session.error":
            return self._session_error(payload)
        if event_name == "session.deleted":
            return self._session_deleted(payload)
        if event_name == "tool.execute.before":
            return self._tool_before(payload)
        if event_name == "tool.execute.after":
            return self._tool_after(payload)
        if event_name == "system.transform":
            return self._system_transform(payload)
        raise BridgeError(422, f"unsupported opencode plugin event {event_name!r}")


def adapt_opencode(event_name: str, payload: dict) -> AdapterResult:
    store = Store()
    try:
        executable = Path(__file__).resolve().parents[2] / "bin" / "kanban-work"

        def start_supervisor(handle: str, native_call_id: str):
            try:
                subprocess.Popen(
                    [sys.executable, str(executable), "supervise", handle, native_call_id],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True,
                )
            except OSError:
                return

        ingress = EventIngestor(store, start_supervisor=start_supervisor)
        return OpenCodeAdapter(store, ingress).adapt(event_name, payload)
    finally:
        store.close()


class AntigravityAdapter(ClaudeCodexAdapter):
    """Translate agy's camelCase hook contract into shared lifecycle events.

    agy has no prompt, session-end or subagent event. A resumed conversation
    fires no SessionStart, so the first PreInvocation can also start one. A
    subagent is its own conversation and names no parent, so it gets its own
    top-level handle."""

    @staticmethod
    def _deny(message: str) -> dict:
        return {"decision": "deny", "reason": message}

    @staticmethod
    def _validate_event(harness: str, event_name: str, payload: dict):
        if harness != "antigravity":
            raise BridgeError(422, f"unsupported lifecycle harness {harness!r}")
        if event_name not in ANTIGRAVITY_EVENTS:
            raise BridgeError(422, f"unsupported antigravity hook event {event_name!r}")
        if not isinstance(payload, dict):
            raise BridgeError(422, "native hook payload must be an object")
        if payload.get("hookEventName") != event_name:
            raise BridgeError(422, "hookEventName does not match invoked event")

    @staticmethod
    def _native(payload: dict) -> tuple[str, str | None]:
        return _bounded(payload.get("conversationId"), "conversationId"), None

    @staticmethod
    def _tool_call(payload: dict) -> dict:
        call = payload.get("toolCall")
        if not isinstance(call, dict):
            raise BridgeError(422, "toolCall must be an object")
        _bounded(call.get("name"), "toolCall.name")
        _bounded(call.get("id"), "toolCall.id")
        return call

    @staticmethod
    def _is_claim_call(call: dict) -> bool:
        if call["name"] == ANTIGRAVITY_CLAIM_TOOL:
            return True
        args = call.get("args")
        return (call["name"] in ANTIGRAVITY_MCP_TOOLS and isinstance(args, dict)
                and args.get("ServerName") == "kanban" and args.get("ToolName") == CLAIM_TOOL)

    @staticmethod
    def _start_id(session_id: str) -> str:
        return _event_id("session-start", "antigravity", session_id)

    def _start(self, payload: dict) -> AdapterResult:
        session_id, _ = self._native(payload)
        checkout = payload.get("cwd")
        if not isinstance(checkout, str) or not os.path.isabs(checkout):
            raise BridgeError(422, "cwd must be an absolute path")
        lifecycle = self.ingress.ingest_event("antigravity", "start", {
            "native_event_id": self._start_id(session_id),
            "native_session_id": session_id,
            "subagent_id": None,
            "checkout": checkout,
            "lifecycle_capable": qualified_client_version("antigravity", None),
        })
        context = _context(self.instructions_provider("antigravity"), lifecycle["handle"])
        # A plain string here is silently ignored; the nested object is required.
        return AdapterResult({"injectSteps": [
            {"systemMessage": {"systemMessage": context}},
        ]}, lifecycle)

    def _invocation(self, payload: dict) -> AdapterResult:
        session_id, _ = self._native(payload)
        # A start can fail after its execution row is written, so the receipt
        # decides. Repeating a start keeps the same handle.
        receipt = self.store.native_event("antigravity", self._start_id(session_id))
        started = None
        if receipt is None or receipt["result"] is None:
            started = self._start(payload)
        execution = self._current("antigravity", session_id, None)
        lifecycle = self._record(
            "antigravity", "activity", execution,
            _event_id("invocation", "antigravity", session_id,
                      str(payload.get("initialNumSteps")), str(payload.get("invocationNum"))),
        )
        # Only the first invocation of a turn can follow a Stop.
        if not payload.get("invocationNum"):
            self.ingress.settle_turn(execution.handle)
        return AdapterResult(started.output if started else {}, lifecycle)

    def _pre_tool(self, payload: dict) -> AdapterResult:
        # None is neutral. Any object without a decision would deny the call.
        try:
            session_id, _ = self._native(payload)
            call = self._tool_call(payload)
            execution = self._current("antigravity", session_id, None)
        except BridgeError:
            return AdapterResult(None)
        if self._is_claim_call(call) and not self.ingress.settle_turn(execution.handle):
            return AdapterResult(self._deny(UNSETTLED_STOP))
        try:
            lifecycle = self._record(
                "antigravity", "tool_start", execution,
                _event_id("tool-start", "antigravity", session_id, None, call["id"]),
                native_call_id=call["id"],
            )
        except BridgeError:
            return AdapterResult(None)
        return AdapterResult(None, lifecycle)

    def _post_tool(self, payload: dict) -> AdapterResult:
        call = self._tool_call(payload)
        outcome = "PostToolUseFailure" if payload.get("error") else "PostToolUse"
        return self._tool_finish("antigravity", outcome, {
            "conversationId": payload.get("conversationId"),
            "tool_use_id": call["id"], "tool_name": call["name"],
        })

    def _turn_stop(self, payload: dict) -> AdapterResult:
        session_id, _ = self._native(payload)
        execution = self._current("antigravity", session_id, None)
        # fullyIdle covers background commands and subagents. Local tool state
        # cannot: a call another hook denied never gets a PostToolUse.
        if payload.get("fullyIdle") is not True:
            return AdapterResult({}, {
                "status": "deferred_active_work", "handle": execution.handle,
                "run_generation": execution.run_generation,
            })
        # The Stop payload carries no turn identity, so the time stands in.
        lifecycle = self._record(
            "antigravity", "stop", execution,
            _event_id("stop", "antigravity", execution.handle, self.now().isoformat()),
        )
        return AdapterResult({}, lifecycle)

    def adapt(self, event_name: str, payload: dict) -> AdapterResult:
        self._validate_event("antigravity", event_name, payload)
        if event_name == "SessionStart":
            return self._start(payload)
        if event_name == "PreInvocation":
            return self._invocation(payload)
        if event_name == "PreToolUse":
            return self._pre_tool(payload)
        if event_name == "PostToolUse":
            return self._post_tool(payload)
        return self._turn_stop(payload)


def adapt_antigravity(event_name: str, payload: dict) -> AdapterResult:
    store = Store()
    try:
        executable = Path(__file__).resolve().parents[2] / "bin" / "kanban-work"

        def start_supervisor(handle: str, native_call_id: str):
            try:
                subprocess.Popen(
                    [sys.executable, str(executable), "supervise", handle, native_call_id],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True,
                )
            except OSError:
                return

        ingress = EventIngestor(store, start_supervisor=start_supervisor)
        return AntigravityAdapter(store, ingress).adapt(event_name, payload)
    finally:
        store.close()
