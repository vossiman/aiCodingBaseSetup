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
# evasion. Whatever it cannot find out (no gh, offline, head not checked out)
# is allowed with one warning line.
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
import datetime, json, os, re, subprocess, sys, time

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


def local_repo(cwd):
    """owner/name of the repo gh would use here, from the remotes alone."""
    remotes = (git(cwd, "remote") or "").split()
    chosen = [r for r in remotes if git(cwd, "config", "remote.%s.gh-resolved" % r) == "base"]
    chosen += [r for r in ("upstream", "github", "origin") if r in remotes] + remotes
    url = git(cwd, "remote", "get-url", chosen[0]) if chosen else None
    found = re.search(r"[/:]([\w.-]+/[\w.-]+?)(\.git)?/?$", url or "")
    return found.group(1) if found else None


def own_process(cwd):
    """A repo with docs/DEV_PROCESS.md runs its own process, not these rules."""
    top = cwd and git(cwd, "rev-parse", "--show-toplevel")
    return bool(top) and os.path.isfile(os.path.join(top, "docs", "DEV_PROCESS.md"))


def slug(repo):
    """owner/name in lower case: T3 prints URLs that way."""
    return "/".join(repo.rstrip("/").split("/")[-2:]).lower() if repo else None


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
RESERVED = {"{", "}", "if", "then", "elif", "else", "fi", "while", "until", "do", "done", "!", "time"}
ASSIGN = re.compile(r"([A-Za-z_]\w*)=(.*)", re.S)


class Shell:
    """Finds the gh calls a command line runs. Quoted text and heredoc bodies
    are data, so a commit message that names a command is not a call."""

    def __init__(self, text, cwd):
        self.s = re.sub(r"\$\(\s*git rev-parse --show-toplevel\s*\)", ".", text)
        self.i, self.cwd, self.vars, self.calls = 0, cwd, {}, []

    def peek(self, text):
        return self.s.startswith(text, self.i)

    def nested(self):
        saved = self.cwd, dict(self.vars)
        self.parse(")")
        self.cwd, self.vars = saved

    def inner(self, text):
        sub = Shell(text, self.cwd)
        sub.vars = dict(self.vars)
        sub.parse()
        self.calls += sub.calls

    def lookup(self, name):
        return self.vars.get(name, os.environ.get(name, UNKNOWN))

    def dollar(self):
        """At a $: consume the expansion, return its text."""
        if self.peek("$("):
            self.i += 2
            self.nested()
            return UNKNOWN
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
                text += self.s[self.i + 1:self.i + 2].replace("\n", "")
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
        for delimiter in pending:
            while self.i < len(self.s):
                end = self.s.find("\n", self.i)
                end = len(self.s) if end < 0 else end
                line = self.s[self.i:end]
                self.i = end + 1
                if line.lstrip("\t") == delimiter:
                    break

    def parse(self, until=None):
        words, word, target, pending = [], None, None, []

        def end_word():
            nonlocal word, target
            if word is not None:
                if target is None:
                    words.append(word)
                elif target == "<<":
                    pending.append(word)
                target = None
            word = None

        def end_command():
            nonlocal words
            end_word()
            if words:
                self.command(words)
            words = []

        while self.i < len(self.s):
            c = self.s[self.i]
            if c == "'":
                end = self.s.find("'", self.i + 1)
                end = len(self.s) if end < 0 else end
                word = (word or "") + self.s[self.i + 1:end]
                self.i = end + 1
            elif c == '"':
                word = (word or "") + self.double_quoted()
            elif self.peek("$'"):
                found = re.compile(r"\$'((?:[^'\\]|\\.)*)'?", re.S).match(self.s, self.i)
                word = (word or "") + found.group(1).replace("\\n", "\n").replace("\\'", "'")
                self.i = found.end()
            elif c == "$":
                word = (word or "") + self.dollar()
            elif c == "`":
                word = (word or "") + self.backtick()
            elif c == "\\":
                if not self.peek("\\\n"):
                    word = (word or "") + self.s[self.i + 1:self.i + 2]
                self.i += 2
            elif c == "\n":
                end_command()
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
                if word is not None and word.isdigit():
                    word = None
                end_word()
                operator = re.compile(r"<<<|<<-?|&>>?|[<>]{1,2}[&|]?").match(self.s, self.i).group()
                self.i += len(operator)
                target = "<<" if operator in ("<<", "<<-") else operator
            elif c in ";&|":
                end_command()
                self.i += 1
            elif c == "(":
                if word is None:
                    end_command()
                self.i += 1
                self.nested()
            elif c == ")":
                end_command()
                self.i += 1
                if until:
                    return
            else:
                word = (word or "") + c
                self.i += 1
        end_command()

    def command(self, words):
        while words and words[0] in RESERVED:
            words = words[1:]
        local = {}
        while words and ASSIGN.fullmatch(words[0]):
            name, value = ASSIGN.fullmatch(words[0]).groups()
            local[name] = value
            words = words[1:]
        if not words:
            self.vars.update(local)
            return
        words, local = self.unwrap(words, local)
        if not words:
            return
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
        elif name == "gh":
            self.gh(words[1:], local)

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

    def gh(self, args, local):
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
        if sub not in VALUE_FLAGS:
            return
        flags, plain = self.flags(sub, rest)
        if "help" in flags or "dry-run" in flags or "disable-auto" in flags:
            return
        repo = flags.get("repo") or local.get("GH_REPO") or self.lookup("GH_REPO")
        self.calls.append({"kind": sub, "cwd": self.cwd, "flags": flags,
                           "pr": plain[0] if plain else None,
                           "repo": None if repo in ("", UNKNOWN) else repo})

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
    """(session, response, calls, raw): calls is what this tool call creates or
    merges; raw is the text that holds a new PR's body."""
    if HARNESS == "antigravity":
        tool = payload.get("toolCall") or {}
        args = tool.get("args") or {}
        session, name = payload.get("conversationId"), tool.get("name") or ""
        cwd, response = args.get("Cwd") or payload.get("cwd"), payload.get("error")
        command = args.get("CommandLine") if name == "run_command" else None
        if name == "call_mcp_tool":
            name = "%s_%s" % (args.get("ServerName"), args.get("ToolName"))
            args = args.get("Arguments") or {}
    else:
        args = payload.get("tool_input") or {}
        session = payload.get("conversation_id" if HARNESS == "cursor" else "session_id")
        name = payload.get("tool_name") or ""
        roots = payload.get("workspace_roots") or [None]
        cwd = payload.get("cwd") or roots[0]
        if HARNESS == "cursor":
            cwd = args.get("cwd") or cwd
        response = [payload.get(k) for k in ("tool_response", "tool_output", "error", "error_message")]
        command = args.get("command") if name in ("Bash", "Shell") else None
    if isinstance(args, str):
        args = json.loads(args)
    cwd = cwd if isinstance(cwd, str) and os.path.isdir(cwd) else os.getcwd()
    if isinstance(command, str):
        shell = Shell(command, cwd)
        shell.parse()
        return session, response, shell.calls, command
    tool = re.search(r"(?:t3[-_]code\W*_*|^MCP:)pull_request_(create|merge)$", name)
    if not tool:
        return session, response, [], ""
    kind = tool.group(1)
    call = {"kind": kind, "cwd": cwd, "repo": args.get("repository"),
            "pr": str(args["number"]) if args.get("number") else None,
            "flags": {"base": args["base"]} if args.get("base") else {}, "t3": True}
    return session, response, [call], args.get("body") or ""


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


def store(session, urls):
    path = state_file(session)
    if not path:
        return
    try:
        os.makedirs(STATE, mode=0o700, exist_ok=True)
        temporary = "%s.%d" % (path, os.getpid())
        with open(temporary, "w", encoding="utf-8") as stream:
            stream.write("".join(u + "\n" for u in dict.fromkeys(urls)))
        os.replace(temporary, path)
        for name in os.listdir(STATE):
            old = os.path.join(STATE, name)
            if time.time() - os.path.getmtime(old) > 60 * 86400:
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


# --- post: record ---------------------------------------------------------------
def record(session, response, calls):
    text = "\n".join(texts(response))
    creates = [c for c in calls if c["kind"] == "create"]
    if not creates or not state_file(session):
        return
    found = []
    if creates[0].get("t3"):
        found = [m.group() for m in PR_URL.finditer(text)][:1]
    elif "already exists" not in text:
        # gh prints the new URL on a line of its own.
        found = [line.strip() for line in re.split(r"\n|\\n", text) if PR_URL.fullmatch(line.strip())]
        others = list(dict.fromkeys(m.group() for m in PR_URL.finditer(text)))
        found = list(dict.fromkeys(found))[:len(creates)] or (others if len(others) == 1 else [])
    failed = payload.get("hook_event_name") in ("PostToolUseFailure", "postToolUseFailure")
    failed = failed or (HARNESS == "antigravity" and payload.get("error"))
    if not found and not failed and creates[-1]["cwd"]:
        # agy shows a hook no output, and a pipe can swallow the URL: ask gh,
        # and take only a PR that is minutes old.
        call = creates[-1]
        head = call["flags"].get("head") or (call["repo"] and git(call["cwd"], "branch", "--show-current"))
        pr, _ = pr_view(call["cwd"], head, call["repo"], "url,state,createdAt")
        try:
            born = datetime.datetime.fromisoformat(pr["createdAt"].replace("Z", "+00:00"))
            if pr["state"] == "OPEN" and time.time() - born.timestamp() < 600:
                found = [pr["url"]]
        except (TypeError, KeyError, ValueError, AttributeError):
            pass
    if found:
        store(session, recorded(session) + found)


# --- pre: create ----------------------------------------------------------------
def body_of(call, raw):
    text = raw
    path = call["flags"].get("body-file")
    if path and path != "-" and UNKNOWN not in path:
        try:
            with open(os.path.join(call["cwd"] or "/", os.path.expanduser(path)), encoding="utf-8",
                      errors="replace") as stream:
                text += "\n" + stream.read(1 << 20)
        except OSError:
            pass
    return text


def gate_create(call, session, raw):
    urls = recorded(session)
    if not urls or own_process(call["cwd"]):
        return
    if re.search(r"(?mi)(?:^|[\"']|\\n)[\s>*_-]*separate pr:[\s*_]*[^\s<\"'*_]", body_of(call, raw)):
        return
    repo = call["repo"] or (call["cwd"] and local_repo(call["cwd"]))
    if not repo:
        warnings.append("cannot tell which repository this PR is for, so a second open PR was not looked for.")
        return
    branch = call["flags"].get("head") or (call["cwd"] and git(call["cwd"], "branch", "--show-current"))
    closed = []
    for url in urls:
        if slug(url.split("/pull/")[0]) != slug(repo):
            continue
        pr, error = pr_view(call["cwd"] or HOME, url, None, "number,state,headRefName,baseRefName")
        if error:
            warnings.append("cannot check whether %s is still open (%s); allowed." % (url, error))
            break
        if pr.get("state") != "OPEN":
            closed.append(url)
            continue
        head, base = pr.get("headRefName"), pr.get("baseRefName")
        if branch and branch.split(":")[-1] == head and call["flags"].get("base") in (None, "", base):
            continue  # the same PR again: gh refuses it, T3 returns it
        deny("one open PR per session and repo. This session already has %s open (branch %s). "
             "Push to that branch instead. A separate PR needs the owner's word: add a line "
             "'Separate PR: <the owner's reason>' to the new PR's body." % (url, head))
    if closed:
        store(session, [u for u in urls if u not in closed])


# --- pre: merge -----------------------------------------------------------------
HEX = re.compile(r"(?<![\w-])`?([0-9a-f]{7,40})`?(?![\w-])")
REVIEWER = re.compile(r"(?i)\b(codex|claude|cursor|antigravity|agy|gemini|grok|gpt-[\w.-]+|opus|sonnet|"
                      r"haiku|fable|astra|sol|luna|neon)\b|\breviewed by\s+\w|"
                      r"\breviewer\W{1,4}(?!none|n/a|tbd|pending)\w")


def review_section(body):
    """The text under 'Independent review', up to the next heading of its level."""
    lines, level = [], 0
    for line in body.splitlines():
        heading = re.match(r"\s{0,3}(#{1,6})\s+(.*)", line)
        title = re.fullmatch(r"\s*(?:#{1,6}\s+)?[*_]*independent review[*_:]*\s*#*\s*", line, re.I)
        if title and (heading or "*" in line or "_" in line):
            level = len(heading.group(1)) if heading else 6
            lines.append("")
        elif heading and level and len(heading.group(1)) <= level:
            level = 0
        elif level:
            lines.append(line)
    return "\n".join(lines) if lines else None


def missing_review(body, cwd, base):
    """None when the body records a review of the head or an ancestor, else
    what is missing."""
    section = review_section(body)
    if section is None:
        return "the PR body has no 'Independent review' section"
    # What tier.sh prints, a review still to come and the commits of fixes
    # name commits that nobody reviewed.
    section = re.sub(r"(?m)^\W*(head: [0-9a-f]{7}|base: .*counted from.*)\W*$", "", section)
    parts = [p for p in re.split(r"(?<=[.;])\s+|\n", section)
             if not re.search(r"(?i)review pending|pending review|not (yet |been )*reviewed|awaiting (a )?review", p)]
    section = re.sub(r"(?i)\bfix\w*\b[^.;|\n]*?\bin\s+(`?[0-9a-f]{7,40}`?(\s*(,|and|&)\s*)*)+", " ", "\n".join(parts))
    if not REVIEWER.search(section):
        return "the 'Independent review' section names no reviewer"
    commits = list(dict.fromkeys(HEX.findall(section)))
    if not commits:
        return "the 'Independent review' section names no reviewed commit (7 or more hex digits)"
    for commit in commits:
        if (git(cwd, "rev-parse", "--verify", "--quiet", commit + "^{commit}")
                and is_ancestor(cwd, commit, "HEAD") and not is_ancestor(cwd, commit, base)):
            return None
    return ("no commit in the 'Independent review' section (%s) is the head or an ancestor of it on this "
            "branch; after a rebase, name the rebased commit" % ", ".join(commits[:5]))


def checkout_of(cwd, head, branch):
    """A worktree of this repo that has the PR head checked out, or holds
    commits on top of it that are not pushed yet."""
    trees, tree = [], None
    for line in (git(cwd, "worktree", "list", "--porcelain") or "").splitlines():
        key, _, value = line.partition(" ")
        if key == "worktree":
            tree = {"path": value}
            trees.append(tree)
        elif tree is not None:
            tree[key] = value
    here = git(cwd, "rev-parse", "--show-toplevel")
    trees.sort(key=lambda t: t["path"] != here)
    for tree in trees:
        if tree.get("HEAD") == head and os.path.isdir(tree["path"]):
            return tree["path"]
    for tree in trees:
        if (branch and tree.get("branch") == "refs/heads/" + branch and os.path.isdir(tree["path"])
                and is_ancestor(tree["path"], head, "HEAD")):
            return tree["path"]
    return None


def gate_merge(call, created, raw):
    cwd, pr_arg = call["cwd"], call["pr"]
    if not cwd or UNKNOWN in (pr_arg or "") or UNKNOWN in (call["repo"] or ""):
        warnings.append("cannot tell which PR this merges, so its review was not checked.")
        return
    if own_process(cwd):
        return
    pr, error = pr_view(cwd, pr_arg, call["repo"], "url,state,body,baseRefName,headRefName,headRefOid")
    if error and created and not pr_arg:
        # Created and merged in one command: the PR does not exist yet.
        default = git(cwd, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD") or ""
        pr = {"url": "this PR", "state": "OPEN", "body": body_of(created, raw),
              "baseRefName": created["flags"].get("base") or default.partition("/")[2],
              "headRefOid": git(cwd, "rev-parse", "HEAD")}
    elif error:
        warnings.append("cannot read the PR (%s), so its review was not checked." % error)
        return
    if pr.get("state") != "OPEN":
        return
    url, base = pr.get("url"), "origin/%s" % pr.get("baseRefName")
    tree = checkout_of(cwd, pr.get("headRefOid"), pr.get("headRefName"))
    if not tree:
        warnings.append("the head of %s is not checked out in this repo, so its review was not checked." % url)
        return
    printed, error = run(["bash", TIER, "--base", base, tree], tree)
    if error:
        warnings.append("tier.sh could not rate %s (%s), so its review was not checked." % (url, error))
        return
    rated = dict(re.findall(r"(?m)^([\w-]+): (.*)$", printed))
    body = re.sub(r"(?s)<!--.*?-->", "", pr.get("body") or "")
    waived = re.search(r"(?mi)^[\s>*_-]*owner waiver:[\s*_]*[^\s<*_]", body) or \
        re.search(r"(?i)merge without review", body)
    if rated.get("tier") in ("single", "council") and not waived:
        missing = missing_review(body, tree, base)
        if missing:
            deny("%s needs a review before the merge: tier %s (%s). Missing: %s. Run the review "
                 "(skill review-by-harness) and record reviewer and reviewed commit in the PR body. "
                 "Only the owner can waive it, with a line 'Owner waiver: <their words>' in the body."
                 % (url, rated["tier"], rated.get("reason"), missing))
    if rated.get("merge") == "ask":
        warnings.append("this repo is set to 'merge: ask': the owner is asked before %s is merged." % url)


try:
    payload = json.load(sys.stdin)
    session, response, calls, raw = read_call(payload)
    if PHASE == "post":
        record(session, response, calls)
    else:
        created = None
        for call in calls:
            if call["kind"] == "create":
                gate_create(call, session, raw)
                created = call
            else:
                gate_merge(call, created, raw)
except Exception as error:  # a broken gate must never block work
    warnings.append("internal error (%s: %s), nothing was checked." % (type(error).__name__, str(error)[:120]))
finish()
PY
out=$(python3 -I -c "$gate" "$harness" "$phase" <<<"$input") || neutral
[ -z "$out" ] || printf '%s\n' "$out"
exit 0
