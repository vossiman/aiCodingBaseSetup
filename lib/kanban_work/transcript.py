"""Find a tool call's result in a Claude Code transcript.

A call that another PreToolUse hook denies gets a result entry but never a
PostToolUse, so the transcript is the only sign that the call has ended.
"""

from __future__ import annotations

import json
import os
import stat

CHUNK = 1 << 20
# A supervisor starts within moments of its call; its result cannot be older.
SUPERVISOR_LOOKBACK = 1 << 20


def transcript_path_ok(value) -> bool:
    return (isinstance(value, str) and value.endswith(".jsonl") and os.path.isabs(value)
            and len(value) <= 4096 and "\0" not in value)


class ResultWatch:
    """Scan a transcript for one call's result, reading each byte once."""

    def __init__(self, path, native_call_id: str, lookback: int | None = None):
        self.path = path if transcript_path_ok(path) else None
        self.offset = 0
        if self.path is not None and lookback is not None:
            try:
                self.offset = max(os.stat(self.path).st_size - lookback, 0)
            except OSError:
                pass
        # Claude writes "tool_use_id" only on the call's tool_result block.
        self.needle = b'"tool_use_id":' + json.dumps(native_call_id).encode()

    def seen(self) -> bool:
        if self.path is None:
            return False
        try:
            fd = os.open(self.path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError:
            return False
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return False
            os.lseek(fd, self.offset, os.SEEK_SET)
            tail = b""
            while chunk := os.read(fd, CHUNK):
                window = tail + chunk
                if self.needle in window:
                    return True
                self.offset += len(chunk)
                tail = window[-(len(self.needle) - 1):]
            # Resume a little early so a needle split across reads is found.
            self.offset = max(self.offset - len(tail), 0)
            return False
        finally:
            os.close(fd)


def result_seen(path, native_call_id: str) -> bool:
    return ResultWatch(path, native_call_id).seen()
