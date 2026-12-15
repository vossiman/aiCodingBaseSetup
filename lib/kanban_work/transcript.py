"""Find tool call results in a Claude Code transcript.

A call that another PreToolUse hook denies gets a result entry but never a
PostToolUse, so the transcript is the only sign that the call has ended.
"""

from __future__ import annotations

import json
import os
import stat

CHUNK = 1 << 20


def transcript_path_ok(value) -> bool:
    return (isinstance(value, str) and value.endswith(".jsonl") and os.path.isabs(value)
            and len(value) <= 4096 and "\0" not in value)


def transcript_size(path) -> int | None:
    if not transcript_path_ok(path):
        return None
    try:
        info = os.stat(path)
    except OSError:
        return None
    return info.st_size if stat.S_ISREG(info.st_mode) else None


def _results(line: bytes, wanted: set[str]) -> set[str]:
    try:
        record = json.loads(line)
        content = record["message"]["content"]
    except (ValueError, TypeError, KeyError):
        return set()
    if not isinstance(content, list):
        return set()
    return {block["tool_use_id"] for block in content
            if isinstance(block, dict) and block.get("type") == "tool_result"
            and block.get("tool_use_id") in wanted}


class ResultWatch:
    """Read a transcript's complete lines once each, collecting answered calls.

    A transcript that was replaced (redaction renames a new file into place)
    or truncated is read again from its start.
    """

    def __init__(self, path, offset: int = 0):
        self.path = path if transcript_path_ok(path) else None
        self.offset = max(offset, 0)
        self.identity = None

    def answered(self, call_ids) -> set[str]:
        wanted = {c for c in call_ids if isinstance(c, str)}
        if self.path is None or not wanted:
            return set()
        try:
            fd = os.open(self.path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError:
            return set()
        found: set[str] = set()
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                return set()
            identity = (info.st_dev, info.st_ino)
            if self.identity is not None and identity != self.identity:
                self.offset = 0
            if info.st_size < self.offset:
                self.offset = 0
            self.identity = identity
            os.lseek(fd, self.offset, os.SEEK_SET)
            # Quoted ids keep a prefix of one id from matching another.
            needles = [json.dumps(c).encode() for c in wanted]
            pending = b""
            while chunk := os.read(fd, CHUNK):
                lines = (pending + chunk).split(b"\n")
                pending = lines.pop()
                for line in lines:
                    self.offset += len(line) + 1
                    if any(n in line for n in needles):
                        found |= _results(line, wanted)
                if found >= wanted:
                    break
            return found
        finally:
            os.close(fd)
