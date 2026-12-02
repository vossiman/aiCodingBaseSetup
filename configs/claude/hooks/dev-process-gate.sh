#!/usr/bin/env bash
# dev-process-gate.sh: checks the two countable events of the dev process.
#
# Managed by the aiCodingBaseSetup blueprint
# (configs/claude/hooks/dev-process-gate.sh); aicoding-sync overwrites local
# edits, so change it there, via PR.
#
#   dev-process-gate.sh <harness> pre|post     (hook JSON on stdin)
#
# pre:  blocks a second open PR of this session in one repo, unless the new
#       body has a line 'Separate PR: <reason>', and a merge whose tier
#       (review-by-harness/tier.sh) needs a review the PR body lacks, unless
#       the body has a line 'Owner waiver: <words>'.
# post: records the PRs this session creates, one URL per line, in
#       ~/.claude/state/dev-process-gate/<harness>-<session>.
#
# What it reads: the T3 Code tools pull_request_create and pull_request_merge,
# and a PLAIN shell command. A leading 'cd <dir> &&' (one word or one quoted
# path) moves the call there first. The rest is plain when it is commands
# joined by && or ; with no $, backtick, |, <, >, ( ), { }, newline,
# shell keyword or word that starts with #. A merge is checked only as the
# first command; after another command, or as a T3 merge without number, it
# is denied. Anything else that calls gh pr create or merge where a command
# can start is a complex command, and the hook does not try to understand it:
#   merge:  allowed, with one warning line that it was not checked.
#   create: allowed when this session has no open PR in the repo, else
#           denied with how to ask for a separate PR in a plain call.
# Words in a commit message or a search pattern are not a call, but quoted
# text with a separator right before the words, or a heredoc line that starts
# with them, is. A repo whose target branch (for a create, the default
# branch) has docs/DEV_PROCESS.md runs its own process and is left alone.
# Fenced code and HTML comments in a PR body count for nothing. Built for an
# honest session that sometimes takes the easy path, not against evasion:
# whatever it cannot find out is allowed with one warning line. Messages
# never quote file text or unchecked arguments.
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
LC_ALL=C grep -qE "pull_request_(create|merge)|${b}gh${b}(.*${b})?pr${b}.*(create|new|merge)" \
  <<<"$input" || neutral
if ! command -v python3 >/dev/null 2>&1; then
  echo "dev-process-gate: python3 is missing, nothing was checked" >&2
  neutral
fi

IFS= read -r -d '' gate <<'PY'
import contextlib, datetime, json, os, re, shlex, stat, subprocess, sys, time

HARNESS, PHASE = sys.argv[1], sys.argv[2]
HOME = os.path.expanduser("~")
STATE = os.environ.get("DEV_PROCESS_GATE_STATE") or HOME + "/.claude/state/dev-process-gate"
TIER = HOME + "/.claude/skills/review-by-harness/tier.sh"
CALL_TIMEOUT = float(os.environ.get("DEV_PROCESS_GATE_TIMEOUT") or 10)
# Below the 60 seconds every registration allows: agy denies on a timeout.
DEADLINE = time.monotonic() + 45
PR_URL = re.compile(r"https://[\w.:-]+/([\w.-]+/[\w.-]+)/pull/\d+")
SLUG = re.compile(r"(?:[\w.-]+/)?([\w.-]+/[\w.-]+?)(?:\.git)?")
BRANCH = re.compile(r"[\w./-]{1,200}")
# Fields that gh 2.45.0 knows. baseRefOid is not one of them.
FIELDS = "url,state,body,baseRefName,headRefName,headRefOid"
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
    """(stdout, error): one of them is None. The error never quotes output."""
    if network and os.environ.get("AICODINGSETUP_SKIP_NETWORK") == "1":
        return None, "network calls are switched off"
    left = min(CALL_TIMEOUT, DEADLINE - time.monotonic())
    if left <= 0:
        return None, "out of time"
    env = dict(os.environ, GH_PROMPT_DISABLED="1", GH_NO_UPDATE_NOTIFIER="1",
               NO_COLOR="1", GIT_TERMINAL_PROMPT="0")
    name = "tier.sh" if argv[0] == "bash" else argv[0]
    try:
        done = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, errors="replace", timeout=left)
    except subprocess.TimeoutExpired:
        return None, name + " timed out"
    except OSError:
        return None, name + " could not run"
    if done.returncode:
        return None, "%s failed with exit code %d" % (name, done.returncode)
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
        found = json.loads(value)
    except ValueError:
        return None, "gh printed no JSON"
    return (found, None) if isinstance(found, dict) else (None, "gh printed no PR")

def is_ancestor(cwd, commit, of):
    return git(cwd, "merge-base", "--is-ancestor", commit, of) is not None

def slug(text):
    """owner/name in lower case (T3 prints URLs that way), or None."""
    found = SLUG.fullmatch((text or "").rstrip("/"))
    return found.group(1).lower() if found else None

def url_repo(url):
    found = PR_URL.fullmatch(url or "")
    return found.group(1).lower() if found else None

def remote_repo(cwd, remote):
    url = git(cwd, "remote", "get-url", remote)
    found = re.search(r"[/:]([\w.-]+/[\w.-]+?)(\.git)?/?$", url or "")
    return found.group(1).lower() if found else None

def local_repo(cwd):
    """owner/name of the repo gh would use here, from the remotes alone."""
    remotes = (git(cwd, "remote") or "").split()
    resolved = {r: git(cwd, "config", "remote.%s.gh-resolved" % r) for r in remotes}
    named = [s for s in map(slug, resolved.values()) if s]
    if named:
        return named[0]
    chosen = [r for r in remotes if resolved[r] == "base"]
    chosen += [r for r in ("upstream", "github", "origin") if r in remotes] + remotes
    return remote_repo(cwd, chosen[0]) if chosen else None

def target_repo(call):
    """owner/name of the repo the call works on, or None."""
    if call["repo"]:
        return slug(call["repo"])
    # T3 does not read GH_REPO; a shell call's gh does.
    env = None if call.get("t3") else os.environ.get("GH_REPO")
    return url_repo(call.get("pr")) or (slug(env) if env else local_repo(call["cwd"]))

def default_branch(cwd):
    ref = git(cwd, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD") or ""
    return ref.partition("/")[2] or None

def own_process(cwd, base):
    """A repo whose target branch has docs/DEV_PROCESS.md runs its own process."""
    return bool(base) and git(cwd, "cat-file", "-e", "origin/%s:docs/DEV_PROCESS.md" % base) is not None

def body_of(call):
    """The new PR's body; a --body-file is read only here, and only when it is a
    regular file: a FIFO or a device would hang the hook."""
    if call.get("body_file") is None:
        return call.get("body")
    if call.get("at"):
        return None  # an earlier command of the call may still write the file
    path = os.path.join(call["cwd"], os.path.expanduser(call["body_file"]))
    try:
        if not stat.S_ISREG(os.stat(path).st_mode):
            return None
        with open(os.open(path, os.O_RDONLY | os.O_NONBLOCK), encoding="utf-8", errors="replace") as stream:
            return stream.read(1 << 20)
    except (OSError, ValueError):
        return None

# --- Shell text: plain commands only --------------------------------------------
VALUE_FLAGS = {
    "create": ({"assignee", "base", "body", "body-file", "head", "label", "milestone", "project",
                "recover", "repo", "reviewer", "template", "title"},
               {"a": "assignee", "B": "base", "b": "body", "F": "body-file", "H": "head", "l": "label",
                "m": "milestone", "p": "project", "R": "repo", "r": "reviewer", "T": "template",
                "t": "title", "f": "fill", "h": "help"}),
    "merge": ({"author-email", "body", "body-file", "match-head-commit", "repo", "subject"},
              {"A": "author-email", "b": "body", "F": "body-file", "R": "repo", "t": "subject", "h": "help"}),
}
NOT_PLAIN = re.compile(r"[$`|<>(){}\n\r]")
KEYWORDS = {"if", "then", "elif", "else", "fi", "for", "while", "until", "do", "done", "case", "esac",
            "select", "function", "eval", "exec", "xargs", "time", "coproc", "!", "[[", "]]", "cd"}
# A gh call behind these is not the command word, so it is not read.
WRAPPERS = {"sudo", "env", "timeout", "nohup", "nice", "command", "builtin", "setsid", "stdbuf", "watch",
            "bash", "sh", "zsh", "dash", "ksh", "fish", "ssh", "script"}
WORD = r"(?<![\w-])%s(?![\w-])"
MENTION = re.compile(r"%s.*?%s.*?%s" % (WORD % "gh", WORD % "pr", WORD % "(create|new|merge)"), re.S)
# In a complex command a gh pr call counts only where a command can start: at
# the start, after ; & | ( { or a line break and the keywords that may follow
# one, as the text of a shell's -c, with assignments and one wrapper in front.
# Words in a commit message, a search pattern or other prose are not a call.
STARTS = (r"(?:(?:^|[;&|\n(){])(?:[ \t]*(?:if|elif|then|else|do|while|until|!)(?![\w-]))*"
          r"|\b(?:bash|sh|zsh|dash|ksh)\b[^\n;&|]*?[ \t]-\w*c[ \t]+['\"])")
LEADING_CD = re.compile(r"\s*cd[ \t]+(?:([^\s'\"$`\\;&|<>(){}#]+)|'([^'$`\\\n]*)'|\"([^\"$`\\\n]*)\")[ \t]*(?:&&|;)")
FLAG_WORDS = r"(?:-\S+(?:[ \t]+[^-\s]\S*)?[ \t]+)*"
CALL_AT = re.compile(
    STARTS + r"[ \t]*(?:\w+=\S*[ \t]+)*"
    r"(?:(?:sudo|env|timeout|nohup|nice|command|builtin|setsid|stdbuf|watch|time|exec|eval|xargs)"
    r"[ \t][^\n;&|]*?(?<=[ \t]))?"
    r"(?:[\w./~-]*/)?gh[ \t]+" + FLAG_WORDS + r"pr[ \t]+" + FLAG_WORDS + r"(create|new|merge)(?![\w-])")

def flags_of(sub, args):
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
                    flags[name] = arg[k:].lstrip("=") or (args[n] if n < len(args) else "")
                    n += 0 if arg[k:] else 1
                    break
                flags[name] = ""
        else:
            plain.append(arg)
    return flags, plain

def gh_call(words, cwd):
    """The gh pr call in the words after gh, or None."""
    rest, n = [], 0
    while n < len(words) and words[n].startswith("-"):
        step = 2 if words[n] in ("-R", "--repo") else 1
        rest, n = rest + words[n:n + step], n + step
    if words[n:n + 1] != ["pr"]:
        return None
    rest += words[n + 1:]
    at = next((k for k, w in enumerate(rest)
               if not w.startswith("-") and (k == 0 or rest[k - 1] not in ("-R", "--repo"))), None)
    if at is None:
        return None
    sub, rest = {"new": "create"}.get(rest[at], rest[at]), rest[:at] + rest[at + 1:]
    if sub not in VALUE_FLAGS:
        return None
    flags, plain = flags_of(sub, rest)
    if any(flags.get(k, "false").lower() not in ("false", "f", "0") for k in ("help", "dry-run", "disable-auto")):
        return None
    body, body_file = None, flags.get("body-file")
    if body_file is None and "body" in flags:
        body = flags["body"]
    elif not {"fill", "fill-first", "fill-verbose", "body-file"} & set(flags):
        body = ""
    return {"kind": sub, "cwd": cwd, "flags": flags, "body": body,
            "body_file": None if body_file == "-" else body_file,
            "pr": plain[0] if plain else None, "repo": flags.get("repo") or None}

def plain_calls(text, cwd):
    """The gh pr calls of a plain command, or None when it is not plain."""
    if NOT_PLAIN.search(text):
        return None
    try:
        lexer = shlex.shlex(text, posix=True, punctuation_chars=";&")
        lexer.whitespace_split, lexer.commenters = True, ""
        tokens = list(lexer)
    except ValueError:
        return None
    if any(t.startswith("#") for t in tokens):
        return None
    commands, words = [], []
    for token in tokens + [";"]:
        if token in ("&&", ";"):
            commands.append(words)
            words = []
        elif token and set(token) <= set(";&"):
            return None
        else:
            words.append(token)
    calls = []
    for at, words in enumerate(filter(None, commands)):
        name = os.path.basename(words[0])
        if name in KEYWORDS or ((name in WRAPPERS or "=" in words[0]) and MENTION.search(" ".join(words))):
            return None
        call = gh_call(words[1:], cwd) if name == "gh" else None
        calls += [dict(call, at=at)] if call else []
    return calls

# --- The tool call --------------------------------------------------------------

def read_call(payload):
    """(session, response, calls): what this tool call creates, merges or edits."""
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
        command = command.strip()
        cd = LEADING_CD.match(command)
        place = cd and os.path.join(cwd, os.path.expanduser(next(filter(None, cd.groups()), ".")))
        if cd and os.path.isdir(place):
            cwd, command, cd = os.path.normpath(place), command[cd.end():].strip(), None
        calls = None if cd else plain_calls(command, cwd)
        if calls is not None:
            return session, response, calls
        found = {m.group(1) for m in CALL_AT.finditer(command.replace("\\\n", " "))}
        if not found:
            return session, response, []
        return session, response, [{"kind": "complex", "cwd": cwd, "repo": None, "flags": {},
                                    "create": bool(found & {"create", "new"}), "merge": "merge" in found}]
    tool = re.search(r"(?:t3[-_]code\W*_*|^MCP:)pull_request_(create|merge)$", name)
    if not tool:
        return session, response, []
    number, repo, base, body = (args.get(k) for k in ("number", "repository", "base", "body"))
    return session, response, [{
        "kind": tool.group(1), "cwd": cwd, "t3": True, "stack": args.get("stack") is True,
        "pr": str(number) if str(number).isdigit() else None,
        "repo": repo if isinstance(repo, str) and repo else None,
        "flags": {"base": base} if isinstance(base, str) else {},
        "body": body if isinstance(body, str) else ""}]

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
                own = re.match(r"(claude|codex|cursor|antigravity|opencode|pi)-", name)
                if own and time.time() - os.path.getmtime(old) > 60 * 86400:
                    os.unlink(old)
    except OSError:
        pass

def walk(value):
    """Every value inside a JSON value, the value itself first. JSON that
    arrives as text (Cursor's tool_output, an MCP text block) is read too."""
    if isinstance(value, str) and value.lstrip()[:1] in ("{", "["):
        try:
            value = json.loads(value)
        except ValueError:
            pass
    yield value
    for item in value.values() if isinstance(value, dict) else value if isinstance(value, list) else ():
        yield from walk(item)

def dicts(value):
    return [v for v in walk(value) if isinstance(v, dict)]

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
        if any(isinstance(item.get(k), int) and item[k] != 0 for k in ("exitCode", "exit_code", "exit")):
            return True
    return bool(re.search(r"(?m)^(?:Exit code:?|Process exited with code) [1-9]\d*\s*$", text))

def look_up(call):
    """The new PR as gh knows it: open and minutes old."""
    head = call["flags"].get("head", "").split(":")[-1]
    if call["repo"] and not head:
        # gh pr view -R needs the branch named.
        head = git(call["cwd"], "branch", "--show-current")
    pr, _ = pr_view(call["cwd"], head or None, call["repo"], "url,state,createdAt")
    try:
        born = datetime.datetime.fromisoformat(pr["createdAt"].replace("Z", "+00:00"))
        if pr["state"] == "OPEN" and time.time() - born.timestamp() < 600 and PR_URL.fullmatch(pr["url"]):
            return [pr["url"]]
    except (TypeError, KeyError, ValueError, AttributeError):
        pass
    return []

def record(session, response, calls):
    creates = [c for c in calls if c["kind"] == "create" or c.get("create")]
    if not creates or not state_file(session):
        return
    t3 = bool(creates[0].get("t3"))
    text = "\n".join(v for v in walk(response) if isinstance(v, str))
    failed = has_failed(response, text)
    if t3:
        # created is false when the branch already had a PR.
        if failed or any(d.get("created") is False for d in dicts(response)):
            return
        urls = [d["url"] for d in dicts(response) if isinstance(d.get("url"), str) and PR_URL.fullmatch(d["url"])]
        found = (urls or [m.group() for m in PR_URL.finditer(text)])[:1]
        update(session, found or look_up(creates[0]))
        return
    text, refused = REFUSED.subn("", text)
    if refused and len(creates) == 1:
        return
    if len(calls) > 1 or calls[0]["kind"] == "complex":
        # Another call may have printed a URL, or the create may not have run.
        update(session, [u for c in creates for u in look_up(c)])
        return
    # gh prints the new URL on a line of its own.
    lines = [line.strip() for line in re.split(r"\n|\\n", text)]
    found = list(dict.fromkeys(line for line in lines if PR_URL.fullmatch(line)))
    # agy shows a hook no output.
    update(session, found if len(found) == 1 else [] if failed else look_up(creates[0]))

# --- pre: create ----------------------------------------------------------------
PLACEHOLDER = re.compile(r"(?i)[\W_]*(?:(?:none|n/a|tbd|tba|todo|pending|not yet|nobody|no one|"
                         r"unknown|unassigned)\b|na\s*$|<|$)")
SEPARATE = ("For a separate PR with the owner's reason, call gh pr create as its own plain command with "
            "--body-file <file>, or use the T3 tool, with a line 'Separate PR: <the owner's reason>' in the body.")

def visible(body):
    """The body without HTML comments and fenced code: examples are not evidence."""
    body = re.sub(r"(?s)<!--.*?-->", "", (body or "").replace("\r\n", "\n"))
    # A fence may sit in a quote or a list item, also right after the list marker.
    return re.sub(r"(?ms)^[ \t>]*(?:(?:[-*+]|\d+[.)])[ \t]+)?(`{3,}|~{3,}).*?(?:^[ \t>]*\1[`~]*[ \t]*$|\Z)", "", body)

def has_line(body, label):
    """True when the body has a line '<label>: <text>' with real text in it.
    The line is not indented: indented text is an example or a code block."""
    found = re.finditer(r"(?mi)^(?:>[ \t]*)*(?:[-*+][ \t]+)?[*_]*%s[*_]*:[ \t*_]*(.*)$" % label, visible(body))
    return any(not PLACEHOLDER.match(m.group(1)) for m in found)

def gate_create(call, session, earlier):
    urls = recorded(session)
    if not urls and not earlier:
        return
    cwd, target = call["cwd"], target_repo(call)
    if not target:
        warnings.append("cannot tell which repository this PR is for, so a second open PR was not looked for.")
        return
    away = target != remote_repo(cwd, "origin")
    if not away and own_process(cwd, default_branch(cwd)):
        return
    urls = [u for u in urls if url_repo(u) == target]
    twice = any(target_repo(c) == target for c in earlier)
    if (not urls and not twice) or has_line(body_of(call), "separate pr"):
        return
    if away:
        warnings.append("%s is not the repository behind origin here, so a second open PR was not looked for."
                        % target)
        return
    if twice:
        deny("one open PR per session and repo. This command creates two in %s. %s" % (target, SEPARATE))
    flags = call["flags"]
    branch = (flags.get("head") or "").split(":")[-1] or git(cwd, "branch", "--show-current")
    base = flags.get("base") or default_branch(cwd)
    closed = []
    for url in urls:
        pr, error = pr_view(cwd, url, None, "number,state,headRefName,baseRefName")
        if error:
            warnings.append("cannot check whether %s is still open (%s); allowed." % (url, error))
            continue
        if pr.get("state") != "OPEN":
            closed.append(url)
            continue
        # The same PR again: gh refuses it, T3 returns the branch's PR. An
        # owner:branch head may be another fork's branch of the same name, and
        # after another command the checkout may be on another branch.
        if (call["kind"] != "complex" and not call.get("at") and branch == pr.get("headRefName")
                and ":" not in flags.get("head", "")):
            if base == pr.get("baseRefName") or (call.get("t3") and not flags.get("base")):
                continue
            if not base:
                warnings.append("cannot tell the base of this PR, so it was not compared with %s." % url)
                continue
        head = pr.get("headRefName")
        deny("one open PR per session and repo. This session already has %s open%s. Push to that branch "
             "instead. %s" % (url, " (branch %s)" % head if BRANCH.fullmatch(head or "") else "", SEPARATE))
    update(session, drop=closed)

# --- pre: merge -----------------------------------------------------------------
HEX = re.compile(r"(?<![\w-])`?([0-9a-f]{7,40})`?(?![\w-])")
REVIEWER = re.compile(r"(?i)\b(codex|claude|cursor|antigravity|agy|gemini|grok|gpt-[\w.-]+|opus|sonnet|"
                      r"haiku|fable|astra|sol|luna|neon)\b")
# A label and the name behind it. The word "reviewer" alone names nobody.
LABEL = re.compile(r"(?i)\b(?:reviewers?\b[*_`]*[ \t]*:|reviewed by\b)([^\n|]*)")
WAIT = r"(?:pending|awaiting|awaited|not yet|yet to|still to|to come|to follow|not (?:been )?reviewed)"
PENDING = re.compile(r"(?i)\b%s\b" % WAIT)
# Outside a table a pending word counts in a sentence about a review, or alone.
ABOUT_REVIEW = re.compile(r"(?i)\b(?:review\w*|round|seat)\b")
ONLY_PENDING = re.compile(r"(?i)[\W_]*(?:%s\b[\W_]*)+" % WAIT)
NOT_REVIEW = re.compile(r"(?i)generated with|co-authored-by:")
# Quoted words are cited, not said: 'a section that says "not yet reviewed"'.
QUOTED = re.compile(r"\"[^\"\n]*\"|“[^”\n]*”|`[^`\n]*`")
SEPARATOR = re.compile(r"(?=.*\|)\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*")

def read_section(section):
    """(text, named, pending): the section without table headers and without
    rows whose reviewer cell is a placeholder; named when another row fills
    that cell; pending when a line outside a table, or a reviewer cell or the
    cell after it, says the review is still to come."""
    lines, kept, named, pending, column, block = section.splitlines(), [], False, False, None, False
    fixes = set()
    for n, line in enumerate(lines):
        first, block = not block, "|" in line
        if not block:
            column, fixes = None, set()
            kept.append(line)
            # A negated form ("no reviews pending") counts too: it is not told from "no findings, review pending".
            pending = pending or any(PENDING.search(s)
                                     and (ABOUT_REVIEW.search(s) or REVIEWER.search(s) or ONLY_PENDING.fullmatch(s))
                                     for s in re.split(r"(?<=[.;!?])\s+", QUOTED.sub("", line)))
            continue
        if SEPARATOR.fullmatch(line):
            continue
        cells = [c.strip() for c in re.split(r"(?<!\\)\|", re.sub(r"^\s*\||\|\s*$", "", line))]
        titles = [bool(re.fullmatch(r"(?i)[\W_]*reviewers?[\W_]*", c)) for c in cells]
        follows = lines[n + 1] if n + 1 < len(lines) else ""
        if SEPARATOR.fullmatch(follows) or (first and not titles[0] and any(titles) and "|" in follows):
            column = next((k for k, c in enumerate(cells) if re.search(r"(?i)\breviewers?\b", c)), None)
            # A column of fix commits names commits that nobody reviewed.
            fixes = {k for k, c in enumerate(cells) if re.search(r"(?i)\bfix", c)}
            continue
        at = 1 if titles[0] else column
        if at is not None:
            pending = pending or any(PENDING.search(c) for c in cells[at:at + 2])
            if PLACEHOLDER.match(cells[at] if at < len(cells) else ""):
                continue
            named = True
        kept.append(" | ".join(c for k, c in enumerate(cells) if k not in fixes) if fixes else line)
    return "\n".join(kept), named, pending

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
    section = review_section(visible(body))
    if section is None:
        return "the PR body has no 'Independent review' section"
    # What tier.sh prints and the commits of fixes name commits that nobody reviewed.
    section = re.sub(r"(?m)^\W*(head: [0-9a-f]{7}|base: .*counted from.*)\W*$", "", section)
    section, named, pending = read_section(section)
    if pending:
        return "the 'Independent review' section says a review is pending"
    parts = [p for p in re.split(r"(?<=[.;])\s+|\n", section)
             if not NOT_REVIEW.search(p) and not any(PLACEHOLDER.match(m.group(1)) for m in LABEL.finditer(p))]
    section = re.sub(r"(?i)\bfix\w*\b[^.;|\n]*?\b(?:in|by|with)\s+(`?[0-9a-f]{7,40}`?(\s*(,|and|&)\s*)*)+", " ",
                     "\n".join(parts))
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
        if tree.get("HEAD") == head and os.path.isdir(tree["path"]):
            return tree["path"], False
    return None, any(branch and tree.get("branch") == "refs/heads/" + branch
                     and is_ancestor(cwd, head, tree.get("HEAD", "")) for tree in trees)

def gate_merge(call):
    cwd, target = call["cwd"], target_repo(call)
    if not target:
        warnings.append("cannot tell which repository this merge is in, so its review was not checked.")
        return
    if target != remote_repo(cwd, "origin"):
        warnings.append("%s is not the repository behind origin here, so the review was not checked." % target)
        return
    if call.get("stack"):
        warnings.append("stack: the other layers of this merge were not checked.")
    # T3 does not read GH_REPO, so a numbered lookup names the repository.
    pinned = target if call.get("t3") and call["pr"] else None
    pr, error = pr_view(cwd, call["pr"], call["repo"] or pinned, FIELDS)
    if error:
        warnings.append("cannot read the PR (%s), so its review was not checked." % error)
        return
    if pr.get("state") != "OPEN":
        return
    url = pr.get("url") if PR_URL.fullmatch(pr.get("url") or "") else "this PR"
    if url_repo(url) != target:
        warnings.append("%s is not in the repository behind origin here, so its review was not checked." % url)
        return
    base, head = pr.get("baseRefName") or "", pr.get("headRefOid") or ""
    if not BRANCH.fullmatch(base) or not re.fullmatch(r"[0-9a-f]{40}", head):
        warnings.append("gh did not name the base and head of %s, so its review was not checked." % url)
        return
    if own_process(cwd, base):
        return
    tree, ahead = checkout_of(cwd, head, pr.get("headRefName"))
    if not tree:
        warnings.append("local commits are not pushed, so the review of %s was not checked." % url if ahead else
                        "the head of %s is not checked out in this repo, so its review was not checked." % url)
        return
    base = "origin/" + base
    if git(tree, "merge-base", base, head) is None:
        warnings.append("%s and the head of %s have no merge base here; fetch, then merge again to have its "
                        "review checked." % (base, url))
        return
    printed, error = run(["bash", TIER, "--base", base, tree], tree)
    if error:
        warnings.append("tier.sh could not rate %s (%s), so its review was not checked." % (url, error))
        return
    rated = dict(re.findall(r"(?m)^([\w-]+): (.*)$", printed))
    body = pr.get("body") or ""
    if rated.get("tier") in ("single", "council") and not has_line(body, "owner waiver"):
        missing = missing_review(body, tree, base, head)
        if missing:
            deny("%s needs a review before the merge: tier %s (%s). Missing: %s. Run the review "
                 "(skill review-by-harness) and record reviewer and reviewed commit in the PR body. "
                 "Only the owner can waive it, with a line 'Owner waiver: <their words>' in the body."
                 % (url, rated["tier"], rated.get("reason"), missing))
    if rated.get("merge") == "ask":
        warnings.append("this repo is set to 'merge: ask': the owner is asked before %s is merged." % url)

def gate(session, calls):
    # Earlier commands of the call could change the PR, its body or the checkout.
    late = [c for c in calls if c["kind"] == "merge" and (c.get("at") or (c.get("t3") and not c["pr"]))]
    if late and not own_process(late[0]["cwd"], default_branch(late[0]["cwd"])):
        deny("name the PR with number so its review can be checked." if late[0].get("t3") else
             "a merge after another command cannot be checked. Run the merge as its own call so it can be checked.")
    earlier = []
    for call in calls:
        if call["kind"] == "complex" and call["merge"]:
            warnings.append("the merge was not checked because the command is not a plain gh pr merge call; "
                            "a plain call or the T3 tool gets it checked.")
        if call["kind"] == "create" or call.get("create"):
            gate_create(call, session, earlier)
            earlier.append(call)
        elif call["kind"] == "merge":
            gate_merge(call)

try:
    payload = json.load(sys.stdin)
    session, response, calls = read_call(payload)
    if PHASE == "post":
        record(session, response, calls)
    elif calls:
        gate(session, calls)
except Exception as error:  # a broken gate must never block work
    warnings.append("internal error (%s), nothing was checked." % type(error).__name__)
finish()
PY
out=$(python3 -I -c "$gate" "$harness" "$phase" <<<"$input") || neutral
[ -z "$out" ] || printf '%s\n' "$out"
exit 0
