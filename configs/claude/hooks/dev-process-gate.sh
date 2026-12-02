#!/usr/bin/env bash
# dev-process-gate.sh: checks the two countable events of the dev process.
#
# Managed by the aiCodingBaseSetup blueprint
# (configs/claude/hooks/dev-process-gate.sh); aicoding-sync overwrites local
# edits, so change it there, via PR.
#
#   dev-process-gate.sh <harness> pre|post     (hook JSON on stdin)
#
# pre:  blocks a second open PR of this session in one repo, and a merge whose
#       tier (review-by-harness/tier.sh) needs a review the PR body lacks.
# post: records the PRs this session creates, one URL per line, in
#       ~/.claude/state/dev-process-gate/<harness>-<session>.
#
# A repo with docs/DEV_PROCESS.md runs its own process and is left alone.
# Built for an honest session that sometimes takes the easy path, not against
# evasion. Whatever it cannot find out (no gh, offline, head not checked out,
# a PR of another repo than origin) is allowed with one warning line; the one
# exception is a new PR whose body it cannot read while this session already
# has one open, which is denied. Two tool calls that create a PR at the same
# moment both pass.
set -u
harness=${1:-claude} phase=${2:-pre}

# No output is neutral for Claude, Codex, OpenCode and pi. agy denies a
# PreToolUse that prints an object without a decision.
neutral() {
  case "$harness:$phase" in cursor:*|antigravity:post) echo '{}' ;; esac
  exit 0
}

input=$(cat)
# Nearly every call ends here. The command is JSON text, so a line break shows
# as \n or \t right before the word.
b='(\\[nt]|[^[:alnum:]_-])'
LC_ALL=C grep -qE "pull_request_(create|merge)|${b}gh[^[:alnum:]_-](.*${b})?pr[^[:alnum:]_-].*(create|new|merge)" \
  <<<"$input" || neutral
if ! command -v python3 >/dev/null 2>&1; then
  echo "dev-process-gate: python3 is missing, nothing was checked" >&2
  neutral
fi

IFS= read -r -d '' gate <<'PY'
import contextlib, datetime, json, os, re, stat, subprocess, sys, time

HARNESS, PHASE = sys.argv[1], sys.argv[2]
HOME = os.path.expanduser("~")
STATE = os.environ.get("DEV_PROCESS_GATE_STATE") or HOME + "/.claude/state/dev-process-gate"
TIER = HOME + "/.claude/skills/review-by-harness/tier.sh"
CALL_TIMEOUT = float(os.environ.get("DEV_PROCESS_GATE_TIMEOUT") or 10)
# Below the 60 seconds every registration allows: agy denies on a timeout.
DEADLINE = time.monotonic() + 45
UNKNOWN = "\0"
PR_URL = re.compile(r"https://[\w.:-]+/([\w.-]+/[\w.-]+)/pull/\d+")
warnings = []


# --- Answers --------------------------------------------------------------------
def out(value):
    print(json.dumps(value))
    sys.exit(0)


def neutral():
    if HARNESS == "cursor" or (HARNESS == "antigravity" and PHASE == "post"):
        out({})
    sys.exit(0)


def deny(reason):
    reason = "dev-process-gate: " + reason
    if HARNESS == "cursor":
        out({"permission": "deny", "user_message": reason, "agent_message": reason})
    if HARNESS == "antigravity":
        out({"decision": "deny", "reason": reason})
    out({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                                "permissionDecision": "deny",
                                "permissionDecisionReason": reason}})


def finish():
    if not warnings or PHASE == "post":
        neutral()
    text = "dev-process-gate: " + " ".join(dict.fromkeys(warnings))
    # agy has no neutral answer that carries text.
    print(text, file=sys.stderr)
    if HARNESS == "cursor":
        out({"additional_context": text})
    if HARNESS == "antigravity":
        sys.exit(0)
    out({"systemMessage": text,
         "hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": text}})


# --- Commands -------------------------------------------------------------------
def run(argv, cwd, network=False):
    """(stdout, error): one of them is None."""
    if network and os.environ.get("AICODINGSETUP_SKIP_NETWORK") == "1":
        return None, "network calls are switched off"
    left = min(CALL_TIMEOUT, DEADLINE - time.monotonic())
    if left <= 0:
        return None, "out of time"
    env = dict(os.environ, GH_PROMPT_DISABLED="1", GH_NO_UPDATE_NOTIFIER="1",
               NO_COLOR="1", GIT_TERMINAL_PROMPT="0")
    try:
        done = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, errors="replace", timeout=left)
    except subprocess.TimeoutExpired:
        return None, argv[0] + " timed out"
    except OSError:
        return None, argv[0] + " could not run"
    if done.returncode:
        lines = done.stderr.strip().splitlines()
        return None, lines[0][:200] if lines else "%s failed" % argv[0]
    return done.stdout, None


def git(cwd, *args):
    value, _ = run(["git", *args], cwd)
    return None if value is None else value.strip()


def pr_view(cwd, pr, repo, fields):
    argv = ["gh", "pr", "view"] + ([pr] if pr else []) + (["-R", repo] if repo else [])
    value, error = run(argv + ["--json", fields], cwd, network=True)
    if error:
        return None, error
    try:
        return json.loads(value), None
    except ValueError:
        return None, "gh printed no JSON"


def is_ancestor(cwd, commit, of):
    return git(cwd, "merge-base", "--is-ancestor", commit, of) is not None


def remote_repo(cwd, remote):
    url = git(cwd, "remote", "get-url", remote)
    found = re.search(r"[/:]([\w.-]+/[\w.-]+?)(\.git)?/?$", url or "")
    return found.group(1) if found else None


def local_repo(cwd):
    """owner/name of the repo gh would use here, from the remotes alone."""
    remotes = (git(cwd, "remote") or "").split()
    resolved = {r: git(cwd, "config", "remote.%s.gh-resolved" % r) for r in remotes}
    named = [v for v in resolved.values() if v and v != "base"]
    if named:
        return named[0]
    chosen = [r for r in remotes if resolved[r] == "base"]
    chosen += [r for r in ("upstream", "github", "origin") if r in remotes] + remotes
    return remote_repo(cwd, chosen[0]) if chosen else None


def target_repo(call):
    """owner/name of the repo this call creates or merges a PR in, or None."""
    if call["repo"]:
        return None if UNKNOWN in call["repo"] else call["repo"]
    url = PR_URL.match(call["pr"] or "")
    return url.group(1) if url else call["cwd"] and local_repo(call["cwd"])


def elsewhere(call, target):
    """True when the target is not the repo behind origin: the local branches,
    docs and settings say nothing about it."""
    origin = call["cwd"] and remote_repo(call["cwd"], "origin")
    return slug(target) != slug(origin)


def default_branch(cwd):
    ref = git(cwd, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD") or ""
    return ref.partition("/")[2] or None


def base_of(call, branch):
    """The branch a create call targets, or None."""
    base = call["flags"].get("base")
    if not base and call["cwd"]:
        base = branch and git(call["cwd"], "config", "branch.%s.gh-merge-base" % branch)
        base = base or default_branch(call["cwd"])
    return None if not base or UNKNOWN in base else base


def branch_of(call):
    """The branch a create call opens the PR for, or None."""
    head = call["flags"].get("head")
    if head and UNKNOWN not in head:
        return head.split(":")[-1]
    return call["cwd"] and git(call["cwd"], "branch", "--show-current")


def own_process(cwd):
    """A repo with docs/DEV_PROCESS.md runs its own process, not these rules."""
    top = cwd and git(cwd, "rev-parse", "--show-toplevel")
    return bool(top) and os.path.isfile(os.path.join(top, "docs", "DEV_PROCESS.md"))


def slug(repo):
    """owner/name in lower case: T3 prints URLs that way."""
    return re.sub(r"\.git$", "", "/".join(re.split("[/:]", repo.rstrip("/"))[-2:]).lower()) if repo else None


# --- Shell text -----------------------------------------------------------------
VALUE_FLAGS = {
    "create": ({"assignee", "base", "body", "body-file", "head", "label", "milestone", "project",
                "recover", "repo", "reviewer", "template", "title"},
               {"a": "assignee", "B": "base", "b": "body", "F": "body-file", "H": "head",
                "l": "label", "m": "milestone", "p": "project", "R": "repo", "r": "reviewer",
                "T": "template", "t": "title", "h": "help"}),
    "merge": ({"author-email", "body", "body-file", "match-head-commit", "repo", "subject"},
              {"A": "author-email", "b": "body", "F": "body-file", "R": "repo", "t": "subject",
               "h": "help"}),
}
RESERVED = {"{", "}", "if", "then", "elif", "else", "fi", "case", "esac", "while", "until", "do", "done", "!",
            "time"}
ASSIGN = re.compile(r"([A-Za-z_]\w*)=(.*)", re.S)


class Shell:
    """Finds the gh calls a command line runs. Quoted text and heredoc bodies
    are data, so a commit message that names a command is not a call.

    Text that is known only further on (a heredoc body follows its line) is a
    box: a list that holds the text, UNKNOWN until it is read.

    A call in an arm of if or case, or next to ||, may not run: it is marked
    "maybe"."""

    def __init__(self, text, cwd):
        self.s, self.i, self.cwd, self.vars, self.calls = text, 0, cwd, {}, []
        self.files, self.outputs, self.maybe = {}, [], 0

    def peek(self, text):
        return self.s.startswith(text, self.i)

    def nested(self):
        """Run what is in the brackets, return what it prints."""
        saved, self.outputs = (self.cwd, dict(self.vars), self.outputs, self.maybe), []
        self.parse(")")
        printed = self.outputs[0][0] if len(self.outputs) == 1 else UNKNOWN
        self.cwd, self.vars, self.outputs, self.maybe = saved
        return printed.rstrip("\n")

    def inner(self, text):
        sub = Shell(text, self.cwd)
        sub.vars, sub.files, sub.maybe = dict(self.vars), self.files, self.maybe
        sub.parse()
        self.calls += sub.calls

    def lookup(self, name):
        return self.vars.get(name, os.environ.get(name, UNKNOWN))

    def dollar(self):
        """At a $: consume the expansion, return its text."""
        if self.peek("$("):
            self.i += 2
            return self.nested()
        found = re.compile(r"\$\{(\w+)\}|\$([A-Za-z_]\w*)").match(self.s, self.i)
        if found:
            self.i = found.end()
            return self.lookup(found.group(1) or found.group(2))
        if self.peek("${"):
            end = self.s.find("}", self.i)
            self.i = len(self.s) if end < 0 else end + 1
            return UNKNOWN
        self.i += 1
        if re.match(r"[0-9?$@#*!-]", self.s[self.i:self.i + 1]):
            self.i += 1
            return UNKNOWN
        return "$"

    def backtick(self):
        end = self.i + 1
        while end < len(self.s) and self.s[end] != "`":
            end += 2 if self.s[end] == "\\" else 1
        self.inner(self.s[self.i + 1:end])
        self.i = end + 1
        return UNKNOWN

    def double_quoted(self):
        self.i += 1
        text = ""
        while self.i < len(self.s) and self.s[self.i] != '"':
            c = self.s[self.i]
            if c == "\\":
                escaped = self.s[self.i + 1:self.i + 2]
                text += "" if escaped == "\n" else escaped if escaped in '$`"\\' else c + escaped
                self.i += 2
            elif c == "$":
                text += self.dollar()
            elif c == "`":
                text += self.backtick()
            else:
                text += c
                self.i += 1
        self.i += 1
        return text

    def heredocs(self, pending):
        for delimiter, strip_tabs, quoted, box in pending:
            lines = []
            while self.i < len(self.s):
                end = self.s.find("\n", self.i)
                end = len(self.s) if end < 0 else end
                line = self.s[self.i:end]
                self.i = end + 1
                if line.lstrip("\t") == delimiter:
                    break
                lines.append((line.lstrip("\t") if strip_tabs else line) + "\n")
            text = "".join(lines)
            box[0] = text if quoted else re.sub(
                r"\\([$`\\])|\$\([^)]*\)|`[^`]*`|\$\{?([A-Za-z_]\w*)\}?",
                lambda m: m.group(1) or (self.lookup(m.group(2)) if m.group(2) else UNKNOWN), text)

    def path(self, name):
        name = os.path.expanduser(name)
        if not name or UNKNOWN in name or (self.cwd is None and not os.path.isabs(name)):
            return None
        return os.path.normpath(os.path.join(self.cwd or "/", name))

    def content(self, name):
        """What is in a file, as a box: written by this command or on disk."""
        path = self.path(name)
        if path in self.files:
            return self.files[path]
        try:
            # A FIFO or a device would hang the hook or take its data.
            if not stat.S_ISREG(os.stat(path or "").st_mode):
                return [UNKNOWN]
            with open(os.open(path, os.O_RDONLY | os.O_NONBLOCK), encoding="utf-8", errors="replace") as stream:
                return [stream.read(1 << 20)]
        except OSError:
            return [UNKNOWN]

    def parse(self, until=None):
        words, word, target, pending = [], None, None, []
        quoted, redirects, piped = False, [], None
        start, alternative = len(self.calls), False

        def end_word():
            nonlocal word, target
            if word is not None:
                if target is None:
                    words.append(word)
                elif target in ("<<", "<<-"):
                    box = [UNKNOWN]
                    pending.append((word, target == "<<-", quoted, box))
                    redirects.append(("box", box))
                else:
                    redirects.append((target, word))
                target = None
            word = None

        def end_command():
            nonlocal words, redirects, piped
            end_word()
            if words or redirects:
                stdin, written = piped, None
                for operator, value in redirects:
                    if operator == "box":
                        stdin = value
                    elif operator == "<<<":
                        stdin = [value]
                    elif operator == "<":
                        stdin = self.content(value)
                    elif operator in (">", ">|", ">>", "&>", "&>>"):
                        written = operator, self.path(value)
                box = self.command(words, stdin) if words else stdin
                box = box or [UNKNOWN]
                self.outputs.append(box)
                if written and written[1]:
                    self.files[written[1]] = box if written[0] in (">", ">|") else [UNKNOWN]
                piped = None
            words, redirects = [], []

        def end_list():
            nonlocal start, alternative
            self.maybe -= alternative
            start, alternative = len(self.calls), False

        while self.i < len(self.s):
            c = self.s[self.i]
            if c == "'":
                end = self.s.find("'", self.i + 1)
                end = len(self.s) if end < 0 else end
                word = (word or "") + self.s[self.i + 1:end]
                quoted = True
                self.i = end + 1
            elif c == '"':
                word = (word or "") + self.double_quoted()
                quoted = True
            elif self.peek("$'"):
                found = re.compile(r"\$'((?:[^'\\]|\\.)*)'?", re.S).match(self.s, self.i)
                word = (word or "") + re.sub(r"(?s)\\(.)", lambda m: {"n": "\n", "t": "\t", "r": "\r"}.get(
                    m.group(1), m.group(1) if m.group(1) in "\\'\"?" else m.group()), found.group(1))
                quoted = True
                self.i = found.end()
            elif c == "$":
                word = (word or "") + self.dollar()
            elif c == "`":
                word = (word or "") + self.backtick()
            elif c == "\\":
                if not self.peek("\\\n"):
                    word = (word or "") + self.s[self.i + 1:self.i + 2]
                    quoted = True
                self.i += 2
            elif c == "\n":
                end_command()
                end_list()
                self.i += 1
                self.heredocs(pending)
                pending.clear()
            elif c in " \t\r":
                end_word()
                self.i += 1
            elif c == "#" and word is None:
                end = self.s.find("\n", self.i)
                self.i = len(self.s) if end < 0 else end
            elif c in "<>" or self.peek("&>"):
                if c in "<>" and self.s[self.i + 1:self.i + 2] == "(":
                    self.i += 2
                    self.nested()
                    word = (word or "") + UNKNOWN
                    continue
                stream = ""
                if word is not None and word.isdigit():
                    stream, word = word, None
                end_word()
                operator = re.compile(r"<<<|<<-?|&>>?|[<>]{1,2}[&|]?").match(self.s, self.i).group()
                self.i += len(operator)
                # 2> does not take what the command prints.
                target = operator if stream in ("", "0", "1") or operator.startswith("<<") else stream + operator
                quoted = False
            elif c == "|" and not self.peek("||"):
                end_command()
                self.i += 1
                piped = self.outputs[-1] if self.outputs else None
            elif self.peek("||"):
                end_command()
                for call in self.calls[start:]:
                    call["maybe"] = True
                self.maybe += not alternative
                alternative = True
                self.i += 2
            elif self.peek("&&"):
                end_command()
                self.i += 2
            elif c in ";&":
                end_command()
                end_list()
                self.i += 1
            elif c == "(":
                if word is None:
                    end_command()
                self.i += 1
                self.nested()
                self.outputs.append([UNKNOWN])
            elif c == ")":
                end_command()
                self.i += 1
                if until:
                    end_list()
                    return
            else:
                word = (word or "") + c
                self.i += 1
        end_command()
        end_list()

    def command(self, words, stdin):
        """Run one command, return what it prints: a box, or None."""
        while words and words[0] in RESERVED:
            self.maybe += words[0] in ("if", "case")
            self.maybe -= words[0] in ("fi", "esac") and self.maybe > 0
            words = words[1:]
        local = {}
        while words and ASSIGN.fullmatch(words[0]):
            name, value = ASSIGN.fullmatch(words[0]).groups()
            local[name] = value
            words = words[1:]
        if not words:
            self.vars.update(local)
            return None
        words, local = self.unwrap(words, local)
        if not words:
            return None
        name = os.path.basename(words[0])
        if name in ("export", "declare", "local", "readonly"):
            for w in words[1:]:
                if ASSIGN.fullmatch(w):
                    key, value = ASSIGN.fullmatch(w).groups()
                    self.vars[key] = value
        elif name in ("cd", "pushd"):
            self.change_dir([w for w in words[1:] if w == "-" or not w.startswith("-")])
        elif name in ("bash", "sh", "zsh", "eval"):
            for flag, text in zip(words[1:], words[2:]):
                if re.fullmatch(r"-[a-z]*c", flag):
                    self.inner(text)
                    break
            if name == "eval":
                self.inner(" ".join(words[1:]))
        elif name == "cat" and words[1:] in ([], ["-"]):
            return stdin
        elif name == "cat" and len(words) == 2 and not words[1].startswith("-"):
            return self.content(words[1])
        elif name == "gh":
            self.gh(words[1:], local, stdin)
        elif name == "git" and words[1:] == ["rev-parse", "--show-toplevel"]:
            top = self.cwd and git(self.cwd, "rev-parse", "--show-toplevel")
            return [top + "\n" if top else UNKNOWN]
        return None

    @staticmethod
    def unwrap(words, local):
        while words:
            name = os.path.basename(words[0])
            if name not in ("command", "builtin", "exec", "env", "sudo", "nohup", "nice", "setsid", "timeout"):
                break
            words = words[1:]
            while words and words[0].startswith("-"):
                takes_value = words[0] in ("-k", "-s", "-n", "-u", "--signal", "--kill-after")
                words = words[2:] if takes_value else words[1:]
            if name == "timeout":
                words = words[1:]
            while words and name in ("env", "sudo") and ASSIGN.fullmatch(words[0]):
                key, value = ASSIGN.fullmatch(words[0]).groups()
                local[key] = value
                words = words[1:]
        return words, local

    def change_dir(self, args):
        target = os.path.expanduser(args[0]) if args else HOME
        if UNKNOWN in target or target == "-" or (self.cwd is None and not os.path.isabs(target)):
            self.cwd = None
            return
        target = os.path.normpath(os.path.join(self.cwd or "/", target))
        self.cwd = target if os.path.isdir(target) else None

    def gh(self, args, local, stdin):
        at = next((n for n in range(len(args) - 1)
                   if args[n] == "pr"), None)
        if at is None:
            return
        rest, sub = args[:at] + args[at + 1:], None
        skip = False
        for n, arg in enumerate(rest):
            if skip:
                skip = False
            elif arg in ("-R", "--repo"):
                skip = True
            elif not arg.startswith("-"):
                sub, rest = {"new": "create"}.get(arg, arg), rest[:n] + rest[n + 1:]
                break
        if sub is None:
            return
        if sub not in VALUE_FLAGS:
            self.calls.append({"kind": sub, "edits_body": sub == "edit" and any(
                re.match(r"-[bF]|--body(-file)?(=|$)", arg) for arg in rest)})
            return
        flags, plain = self.flags(sub, rest)
        if "help" in flags or "dry-run" in flags or "disable-auto" in flags:
            return
        repo = flags.get("repo") or local.get("GH_REPO") or self.vars.get("GH_REPO") or os.environ.get("GH_REPO")
        body = None
        if "body-file" in flags:
            body = (stdin or [UNKNOWN]) if flags["body-file"] == "-" else self.content(flags["body-file"])
        elif "body" in flags:
            body = [flags["body"]]
        self.calls.append({"kind": sub, "cwd": self.cwd, "flags": flags, "body": body,
                           "pr": plain[0] if plain else None, "repo": repo or None, "maybe": self.maybe > 0})

    @staticmethod
    def flags(sub, args):
        value_flags, short = VALUE_FLAGS[sub]
        flags, plain, n = {}, [], 0
        while n < len(args):
            arg = args[n]
            n += 1
            if arg.startswith("--"):
                name, eq, value = arg[2:].partition("=")
                if name in value_flags and not eq:
                    value = args[n] if n < len(args) else ""
                    n += 1
                flags[name] = value
            elif arg.startswith("-") and len(arg) > 1:
                for k, letter in enumerate(arg[1:], 2):
                    name = short.get(letter, letter)
                    if name in value_flags:
                        flags[name] = arg[k:].lstrip("=")
                        if not arg[k:]:
                            flags[name] = args[n] if n < len(args) else ""
                            n += 1
                        break
                    flags[name] = ""
            else:
                plain.append(arg)
        return flags, plain


# --- The tool call --------------------------------------------------------------
def read_call(payload):
    """(session, response, calls): calls is what this tool call creates or merges."""
    def decoded(args):
        return (json.loads(args) if isinstance(args, str) else args) or {}

    if HARNESS == "antigravity":
        tool = payload.get("toolCall") or {}
        args = decoded(tool.get("args"))
        session, name = payload.get("conversationId"), tool.get("name") or ""
        cwd, response = args.get("Cwd") or payload.get("cwd"), [payload.get("error")]
        command = args.get("CommandLine") if name == "run_command" else None
        if name == "call_mcp_tool":
            name = "%s_%s" % (args.get("ServerName"), args.get("ToolName"))
            args = decoded(args.get("Arguments"))
    else:
        args = decoded(payload.get("tool_input"))
        session = payload.get("conversation_id" if HARNESS == "cursor" else "session_id")
        name = payload.get("tool_name") or ""
        roots = payload.get("workspace_roots") or [None]
        cwd = payload.get("cwd") or roots[0]
        if HARNESS == "cursor":
            own = args.get("working_directory") or args.get("cwd")
            cwd = os.path.join(cwd or "", own) if isinstance(own, str) and own else cwd
        response = [payload.get(k) for k in ("tool_response", "tool_output", "error", "error_message")]
        command = args.get("command") if name in ("Bash", "Shell") else None
    cwd = cwd if isinstance(cwd, str) and os.path.isdir(cwd) else os.getcwd()
    if isinstance(command, str):
        shell = Shell(command, cwd)
        shell.parse()
        return session, response, shell.calls
    tool = re.search(r"(?:t3[-_]code\W*_*|^MCP:)pull_request_(create|merge)$", name)
    if not tool:
        return session, response, []
    call = {"kind": tool.group(1), "cwd": cwd, "repo": args.get("repository"),
            "pr": str(args["number"]) if args.get("number") else None,
            "flags": {"base": args["base"]} if args.get("base") else {},
            "body": [args.get("body") or ""], "t3": True, "stack": args.get("stack") is True}
    return session, response, [call]


def state_file(session):
    if not isinstance(session, str) or not re.fullmatch(r"[\w.-]{1,200}", session):
        return None
    return "%s/%s-%s" % (STATE, HARNESS, session)


def recorded(session):
    try:
        with open(state_file(session) or "", encoding="utf-8") as stream:
            return stream.read().split()
    except OSError:
        return []


@contextlib.contextmanager
def locked():
    """One writer at a time where the system has flock; never waits long."""
    with open(STATE + "/.lock", "w") as stream:
        try:
            import fcntl
            give_up = time.monotonic() + 5
            while True:
                try:
                    fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() > give_up:
                        break
                    time.sleep(0.02)
        except (ImportError, OSError):
            pass
        yield


def update(session, add=(), drop=()):
    path = state_file(session)
    if not path or not (add or drop):
        return
    try:
        os.makedirs(STATE, mode=0o700, exist_ok=True)
        with locked():
            urls = [u for u in recorded(session) + list(add) if u not in drop]
            temporary = "%s.%d" % (path, os.getpid())
            with open(temporary, "w", encoding="utf-8") as stream:
                stream.write("".join(u + "\n" for u in dict.fromkeys(urls)))
            os.replace(temporary, path)
            for name in os.listdir(STATE):
                old = os.path.join(STATE, name)
                if name != ".lock" and time.time() - os.path.getmtime(old) > 60 * 86400:
                    os.unlink(old)
    except OSError:
        pass


def texts(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for item in value.values():
            yield from texts(item)
    elif isinstance(value, list):
        for item in value:
            yield from texts(item)


def dicts(value):
    if isinstance(value, dict):
        yield value
    for item in value.values() if isinstance(value, dict) else value if isinstance(value, list) else ():
        yield from dicts(item)


def unpack(value, deep):
    """JSON that arrives as text: Cursor's tool_output, and with deep the
    result inside an MCP text block."""
    if isinstance(value, str) and value.lstrip()[:1] in ("{", "["):
        try:
            value = json.loads(value)
        except ValueError:
            return value
    if deep and isinstance(value, dict):
        return {k: unpack(v, deep) for k, v in value.items()}
    if deep and isinstance(value, list):
        return [unpack(v, deep) for v in value]
    return value


# --- post: record ---------------------------------------------------------------
REFUSED = re.compile(r"pull request create failed[^\n]*|"
                     r"a pull request for branch [^\n]* already exists:?\s*(?:https://\S+)?")


def has_failed(response, text):
    if payload.get("hook_event_name") in ("PostToolUseFailure", "postToolUseFailure"):
        return True
    if HARNESS == "antigravity" and payload.get("error"):
        return True
    for item in dicts(response):
        if item.get("isError") is True:
            return True
        for key in ("exitCode", "exit_code", "exit"):
            if isinstance(item.get(key), int) and item[key] != 0:
                return True
    return bool(re.search(r"(?m)^(?:Exit code:?|Process exited with code) [1-9]\d*\s*$", text))


def look_up(creates):
    """The new PRs as gh knows them: open and minutes old."""
    found = []
    for call in creates:
        if not call["cwd"] or UNKNOWN in (call["repo"] or ""):
            continue
        explicit = call["flags"].get("head") or call["repo"]
        pr, _ = pr_view(call["cwd"], branch_of(call) if explicit else None, call["repo"], "url,state,createdAt")
        try:
            born = datetime.datetime.fromisoformat(pr["createdAt"].replace("Z", "+00:00"))
            if pr["state"] == "OPEN" and time.time() - born.timestamp() < 600:
                found.append(pr["url"])
        except (TypeError, KeyError, ValueError, AttributeError):
            pass
    return found


def record(session, response, calls):
    creates = [c for c in calls if c["kind"] == "create"]
    if not creates or not state_file(session):
        return
    t3 = bool(creates[0].get("t3"))
    response = [unpack(r, t3) for r in response]
    text = "\n".join(texts(response))
    failed = has_failed(response, text)
    if t3:
        # created is false when the branch already had a PR.
        if failed or any(d.get("created") is False for d in dicts(response)):
            return
        urls = [d["url"] for d in dicts(response) if isinstance(d.get("url"), str) and PR_URL.fullmatch(d["url"])]
        found = (urls or [m.group() for m in PR_URL.finditer(text)])[:1]
    else:
        text, refused = REFUSED.subn("", text)
        if refused and len(creates) == 1:
            return
        if len(calls) > 1:
            # Another gh pr call may have printed the URL, or the create may not have run.
            update(session, look_up(creates))
            return
        # gh prints the new URL on a line of its own.
        lines = [line.strip() for line in re.split(r"\n|\\n", text)]
        found = list(dict.fromkeys(line for line in lines if PR_URL.fullmatch(line)))
        found = found or list(dict.fromkeys(m.group() for m in PR_URL.finditer(text)))
        found = found if len(found) == 1 else []
    if not found and not failed:
        # agy shows a hook no output, and a pipe can swallow the URL.
        found = look_up(creates)
    update(session, found)


# --- pre: create ----------------------------------------------------------------
PLACEHOLDER = re.compile(r"(?i)[\W_]*(?:(?:none|n/a|tbd|tba|todo|pending|not yet|nobody|no one|"
                         r"unknown|unassigned)\b|na\s*$|<|$)")


def has_line(body, label):
    """True when the body has a line '<label>: <text>' with real text in it."""
    found = re.finditer(r"(?mi)^[ \t>*_-]*%s:[ \t*_]*(.*)$" % label, body)
    return any(not PLACEHOLDER.match(m.group(1)) for m in found)


def body_of(call):
    """The new PR's body. UNKNOWN stands where it cannot be told."""
    if call["body"] is not None:
        return call["body"][0]
    fill = any(f in call["flags"] for f in ("fill", "f", "fill-verbose", "fill-first"))
    return UNKNOWN if fill else ""


def gate_create(call, session, pending):
    urls = recorded(session)
    if not urls and not pending:
        return
    target = target_repo(call)
    away = elsewhere(call, target)
    if (not away and own_process(call["cwd"])) or has_line(body_of(call), "separate pr"):
        return
    if not target:
        warnings.append("cannot tell which repository this PR is for, so a second open PR was not looked for.")
        return
    urls = [u for u in urls if slug(u.split("/pull/")[0]) == slug(target)]
    twice = not call.get("maybe") and any(not c.get("maybe") and slug(target_repo(c)) == slug(target) for c in pending)
    if not urls and not twice:
        return
    if away:
        warnings.append("%s is not the repository behind origin here, so a second open PR was not looked for."
                        % target)
        return
    separate = ("A separate PR needs the owner's word: add a line 'Separate PR: <the owner's reason>' "
                "to the new PR's body.")
    if twice:
        deny("one open PR per session and repo. This command creates two in %s. %s" % (target, separate))
    branch, closed = branch_of(call), []
    for url in urls:
        pr, error = pr_view(call["cwd"], url, None, "number,state,headRefName,baseRefName")
        if error:
            warnings.append("cannot check whether %s is still open (%s); allowed." % (url, error))
            break
        if pr.get("state") != "OPEN":
            closed.append(url)
            continue
        # owner:branch may be another fork's branch of the same name.
        if branch and branch == pr.get("headRefName") and ":" not in call["flags"].get("head", ""):
            # The same PR again: gh refuses it, T3 returns the branch's PR.
            base = base_of(call, branch)
            if base == pr.get("baseRefName") or (call.get("t3") and not call["flags"].get("base")):
                continue
            if not base:
                warnings.append("cannot tell the base of this PR, so it was not compared with %s." % url)
                continue
        deny("one open PR per session and repo. This session already has %s open (branch %s). "
             "Push to that branch instead. %s" % (url, pr.get("headRefName"), separate))
    if closed:
        update(session, drop=closed)


# --- pre: merge -----------------------------------------------------------------
HEX = re.compile(r"(?<![\w-])`?([0-9a-f]{7,40})`?(?![\w-])")
REVIEWER = re.compile(r"(?i)\b(codex|claude|cursor|antigravity|agy|gemini|grok|gpt-[\w.-]+|opus|sonnet|"
                      r"haiku|fable|astra|sol|luna|neon)\b")
# A label and the name behind it. The word "reviewer" alone names nobody.
LABEL = re.compile(r"(?i)\b(?:reviewers?\b[*_`]*[ \t]*:|reviewed by\b)([^\n|]*)")
PENDING = re.compile(r"(?i)\b(pending|awaiting|awaited|not yet|yet to|still to|to come|to follow|"
                     r"not (been )?reviewed)\b")
NOT_REVIEW = re.compile(r"(?i)generated with|co-authored-by:")
SEPARATOR = re.compile(r"(?=.*\|)\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*")


def without_empty_rows(section):
    """(text, named): the section without table headers and without rows whose
    reviewer cell is a placeholder; named when another row fills that cell."""
    lines, kept, named, column, block = section.splitlines(), [], False, None, False
    for n, line in enumerate(lines):
        first, block = not block, "|" in line
        if not block:
            column = None
            kept.append(line)
            continue
        if SEPARATOR.fullmatch(line):
            continue
        cells = [c.strip() for c in re.split(r"(?<!\\)\|", re.sub(r"^\s*\||\|\s*$", "", line))]
        titles = [bool(re.fullmatch(r"(?i)[\W_]*reviewers?[\W_]*", c)) for c in cells]
        if (n + 1 < len(lines) and SEPARATOR.fullmatch(lines[n + 1])) or (first and len(cells) > 1 and any(titles)):
            column = next((k for k, c in enumerate(cells) if re.search(r"(?i)\breviewers?\b", c)), None)
            continue
        at = 1 if titles[0] else column
        if at is not None:
            if PLACEHOLDER.match(cells[at] if at < len(cells) else ""):
                continue
            named = True
        kept.append(line)
    return "\n".join(kept), named


def review_section(body):
    """The text under 'Independent review', up to the next heading of its level."""
    lines, level = [], 0
    for line in body.splitlines():
        heading = re.match(r"\s{0,3}(#{1,6})\s+(.*)", line)
        title = re.match(r"[*_]*independent review\b", heading.group(2), re.I) if heading else \
            re.fullmatch(r"\s*[*_]+independent review[*_:]+\s*", line, re.I)
        if title:
            level = len(heading.group(1)) if heading else 6
            lines.append("")
        elif heading and level and len(heading.group(1)) <= level:
            level = 0
        elif level:
            lines.append(line)
    return "\n".join(lines) if lines else None


def missing_review(body, cwd, base, head):
    """None when the body records a review of the PR's head or an ancestor of
    it, else what is missing."""
    section = review_section(body)
    if section is None:
        return "the PR body has no 'Independent review' section"
    if PENDING.search(section):
        return "the 'Independent review' section says a review is pending"
    # What tier.sh prints and the commits of fixes name commits that nobody reviewed.
    section = re.sub(r"(?m)^\W*(head: [0-9a-f]{7}|base: .*counted from.*)\W*$", "", section)
    section, named = without_empty_rows(section)
    parts = [p for p in re.split(r"(?<=[.;])\s+|\n", section)
             if not NOT_REVIEW.search(p) and not any(PLACEHOLDER.match(m.group(1)) for m in LABEL.finditer(p))]
    section = re.sub(r"(?i)\bfix\w*\b[^.;|\n]*?\bin\s+(`?[0-9a-f]{7,40}`?(\s*(,|and|&)\s*)*)+", " ", "\n".join(parts))
    if not (named or REVIEWER.search(section) or LABEL.search(section)):
        return "the 'Independent review' section names no reviewer"
    commits = list(dict.fromkeys(HEX.findall(section)))
    if not commits:
        return "the 'Independent review' section names no reviewed commit (7 or more hex digits)"
    for commit in commits:
        if (git(cwd, "rev-parse", "--verify", "--quiet", commit + "^{commit}")
                and is_ancestor(cwd, commit, head) and not is_ancestor(cwd, commit, base)):
            return None
    return ("no commit in the 'Independent review' section (%s) is the head or an ancestor of it on this "
            "branch; after a rebase, name the rebased commit" % ", ".join(commits[:5]))


def checkout_of(cwd, head, branch):
    """(path, ahead): a worktree of this repo that has the PR head checked out,
    or whether one holds commits on top of it that are not pushed."""
    trees, tree = [], None
    for line in (git(cwd, "worktree", "list", "--porcelain") or "").splitlines():
        key, _, value = line.partition(" ")
        if key == "worktree":
            tree = {"path": value}
            trees.append(tree)
        elif tree is not None:
            tree[key] = value
    for tree in trees:
        if head and tree.get("HEAD") == head and os.path.isdir(tree["path"]):
            return tree["path"], False
    return None, any(branch and tree.get("branch") == "refs/heads/" + branch
                     and is_ancestor(cwd, head, tree.get("HEAD", "")) for tree in trees)


def gate_merge(call, created):
    cwd, pr_arg = call["cwd"], call["pr"]
    if not cwd or UNKNOWN in (pr_arg or "") or UNKNOWN in (call["repo"] or ""):
        warnings.append("cannot tell which PR this merges, so its review was not checked.")
        return
    target = target_repo(call)
    if elsewhere(call, target):
        warnings.append("%s is not the repository behind origin here, so the review was not checked." % target)
        return
    if own_process(cwd):
        return
    if call.get("stack"):
        warnings.append("stack: the other layers of this merge were not checked.")
    pr, error = pr_view(cwd, pr_arg, call["repo"], "url,state,body,baseRefName,baseRefOid,headRefName,headRefOid")
    if created and not pr_arg and (error or pr.get("state") != "OPEN"):
        # Created and merged in one command: the PR does not exist yet.
        pr = {"url": "this PR", "state": "OPEN", "body": body_of(created),
              "baseRefName": base_of(created, branch_of(created)),
              "headRefOid": git(cwd, "rev-parse", "HEAD")}
    elif error:
        warnings.append("cannot read the PR (%s), so its review was not checked." % error)
        return
    if pr.get("state") != "OPEN":
        return
    url, base, head = pr.get("url") or "this PR", "origin/%s" % pr.get("baseRefName"), pr.get("headRefOid")
    if "/pull/" in url and slug(url.split("/pull/")[0]) != slug(target):
        warnings.append("%s is not in the repository behind origin here, so its review was not checked." % url)
        return
    tree, ahead = checkout_of(cwd, head, pr.get("headRefName"))
    if not tree:
        warnings.append("local commits are not pushed, so the review of %s was not checked." % url if ahead else
                        "the head of %s is not checked out in this repo, so its review was not checked." % url)
        return
    known = git(tree, "rev-parse", "--verify", "--quiet", base + "^{commit}")
    if pr.get("baseRefOid", known) != known:
        warnings.append("%s is behind; fetch and merge again to have the review of %s checked." % (base, url))
        return
    printed, error = run(["bash", TIER, "--base", base, tree], tree)
    if error:
        warnings.append("tier.sh could not rate %s (%s), so its review was not checked." % (url, error))
        return
    rated = dict(re.findall(r"(?m)^([\w-]+): (.*)$", printed))
    body = re.sub(r"(?s)<!--.*?-->", "", pr.get("body") or "")
    if rated.get("tier") in ("single", "council") and not has_line(body, "owner waiver"):
        missing = missing_review(body, tree, base, head)
        if missing and UNKNOWN in body:
            warnings.append("the body of %s cannot be read before it exists, so its review was not checked." % url)
            missing = None
        if missing:
            deny("%s needs a review before the merge: tier %s (%s). Missing: %s. Run the review "
                 "(skill review-by-harness) and record reviewer and reviewed commit in the PR body. "
                 "Only the owner can waive it, with a line 'Owner waiver: <their words>' in the body."
                 % (url, rated["tier"], rated.get("reason"), missing))
    if rated.get("merge") == "ask":
        warnings.append("this repo is set to 'merge: ask': the owner is asked before %s is merged." % url)


try:
    payload = json.load(sys.stdin)
    session, response, calls = read_call(payload)
    if PHASE == "post":
        record(session, response, calls)
    else:
        if any(c.get("edits_body") for c in calls):
            for call in calls:
                if call["kind"] == "merge" and not own_process(call["cwd"]):
                    deny("this command edits a PR body and merges: the merge would check the old body. "
                         "Edit the PR body in its own call, then merge.")
        created = []
        for call in calls:
            if call["kind"] == "create":
                gate_create(call, session, created)
                created.append(call)
            elif call["kind"] == "merge":
                gate_merge(call, created[-1] if created else None)
except Exception as error:  # a broken gate must never block work
    warnings.append("internal error (%s: %s), nothing was checked." % (type(error).__name__, str(error)[:120]))
finish()
PY
out=$(python3 -I -c "$gate" "$harness" "$phase" <<<"$input") || neutral
[ -z "$out" ] || printf '%s\n' "$out"
exit 0
