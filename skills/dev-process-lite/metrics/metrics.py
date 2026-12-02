#!/usr/bin/env python3
"""Dev process metrics: collect (transcripts), prs (GitHub), report (Markdown).

README.md in this folder has the commands and the definitions. `collect` must
stay runnable as `python3 - collect ...` on another host, so this is one file
without imports outside the standard library.
"""
import argparse
import fnmatch
import glob
import json
import os
import platform
import re
import subprocess
import sys
import time
from collections import Counter, defaultdict
from datetime import date, datetime, timedelta

SCHEMA = 'dev-process-metrics'


def fail(msg):
    print(f'metrics.py: {msg}', file=sys.stderr)
    sys.exit(2)


def day(text):
    try:
        return date.fromisoformat(text).isoformat()
    except ValueError:
        raise argparse.ArgumentTypeError(f'{text!r} is not a date (YYYY-MM-DD)')


def emit(doc):
    json.dump(doc, sys.stdout, indent=1, sort_keys=True)
    print()


# --- collect -------------------------------------------------------------------

DISTILLER = 'Review the new session activity'
WORKER = re.compile(
    r'\[T3 Code: (the agent|this message came through)|Act as the|# Worker rules|Read-only check|'
    r'(Update|Rewrite) one wiki entry|File this durable lesson|Review vossiman/')
WORKER_EARLY = re.compile(r'You are (a worker|an implementer)')
PROBE = re.compile(r'secret word|probe\.txt|\.netrc|Call mcp__brave')
# Claude Code spells the skill /wrapup, Codex $wrapup.
WRAPUP = re.compile(r'<command-(?:name|message)>/?wrapup\b|^[/$]wrapup\b')
NOT_A_PROMPT = (
    '<local-command', '<system-reminder>', '<task-notification', 'Caveat:', '[Request interrupted',
    'Base directory for this skill', '<user-prompt-submit-hook', 'This session is being continued')
# The board's grammar, except that a key needs a letter: 2026-12 is a date.
TICKET_KEY = re.compile(r'(?<![A-Za-z0-9])(?=[0-9]*[A-Z])[A-Z0-9]+-[1-9][0-9]*(?![A-Za-z0-9])')
PLAN = re.compile(
    r'\b(all|these|the) (open )?(tickets|issues|todos)\b|work (through|off) the (board|backlog)|\bbacklog\b|'
    r'implement the plan|execute the plan|the following tasks', re.I)
NOT_IMPLEMENTING = {'Explore', 'Plan', 'claude-code-guide', 'web-fetch', 'llmwiki-distiller', 'statusline-setup'}
PROCESS_FILE = re.compile(r'policy\.md|SKILL\.md|detect\.sh')
# The four reasons a leftover ticket may give in its first line.
REASON = re.compile(
    r'\bowner|third[- ]party|authori[sz]|paid|another (live )?session|other session|separate work|'
    r'larger work|estimate|more than (about )?an hour|\bdeferred\b|\breason [1-4]\b', re.I)
REFUSED = re.compile(r'^--model is not a model id', re.M)
# Same pattern as review-by-harness/run.sh.
MODEL_ID = re.compile(r'[A-Za-z0-9][\]\[A-Za-z0-9._:/=,-]*')


def text_of(content):
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ''
    return '\n'.join(b.get('text') or text_of(b.get('content')) for b in content if isinstance(b, dict))


def user_prompt(record):
    if record.get('type') != 'user' or record.get('isMeta'):
        return None
    content = (record.get('message') or {}).get('content')
    if isinstance(content, list):
        if any(isinstance(b, dict) and b.get('type') == 'tool_result' for b in content):
            return None
        content = '\n'.join(b.get('text', '') for b in content if isinstance(b, dict) and b.get('type') == 'text')
    if not isinstance(content, str):
        return None
    content = content.strip()
    if not content or content.startswith(NOT_A_PROMPT):
        return None
    return content


def repo_of(cwd):
    cwd = re.sub(r'/\.claude/worktrees/.*', '', cwd or '')
    for pattern in (r'/\.t3/worktrees/([^/]+)', r'/(?:checkouts|workspaces)/([^/]+)'):
        match = re.search(pattern, cwd)
        if match:
            return re.sub(r'-git-devpod$', '', match.group(1))
    if '/.t3/scratch' in cwd:
        return 't3-scratch'
    match = re.search(r'/local_dev/(.+)', cwd)
    if not match:
        return 'other'
    parts = match.group(1).split('/')
    return parts[-1] if parts[0] == 'devMachine' else parts[0]


def session_kind(first, cwd, entry, prompts):
    if first is None:
        return 'empty'
    if first.startswith(DISTILLER):
        return 'distiller'
    if WORKER.match(first) or WORKER_EARLY.search(first[:300]):
        return 'worker'
    if first.startswith('Review this pull request') or '/review-pr' in (cwd or ''):
        return 'reviewer'
    if PROBE.search(first[:200]):
        return 'probe'
    # T3 wrote sdk-ts for interactive sessions until November 2026.
    if entry == 'sdk-cli' or (entry == 'sdk-ts' and prompts < 2):
        return 'headless'
    return 'main'


def records(path):
    with open(path, errors='replace') as handle:
        for line in handle:
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if isinstance(record, dict):
                yield record


def blocks(record, kind):
    content = (record.get('message') or {}).get('content')
    if isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get('type') == kind:
                yield block


def has_reason(ticket_args):
    lines = str(ticket_args.get('body') or ticket_args.get('description') or '').strip().splitlines()
    return bool(ticket_args.get('reason') or (lines and REASON.search(lines[0])))


def refused_launches(record):
    return sum(1 for b in blocks(record, 'tool_result') if REFUSED.search(text_of(b.get('content'))))


def scan_claude(path, in_range):
    """Facts of one session. Only records inside the range count; the kind of
    the session comes from its first prompt, wherever that lies."""
    sid = cwd = entry = first = start = end = None
    prompts = users = deleg = prs = refused = wrapups = tickets = wrapup_tickets = with_reason = 0
    claims, keys = set(), set()
    invoked = plan = in_wrapup = False
    for record in records(path):
        sid = sid or record.get('sessionId')
        cwd = cwd or record.get('cwd')
        entry = entry or record.get('entrypoint')
        prompt = user_prompt(record)
        if prompt is not None:
            prompts += 1
            first = first or prompt[:400]
        stamp = record.get('timestamp') or ''
        if not in_range(stamp):
            if prompt is not None:
                in_wrapup = bool(WRAPUP.search(prompt[:200]))
            continue
        start, end = start or stamp, stamp
        if prompt is not None:
            in_wrapup = bool(WRAPUP.search(prompt[:200]))
            wrapups += in_wrapup
            if not prompt.startswith('[T3 Code: the agent'):
                users += 1
                keys.update(TICKET_KEY.findall(prompt[:4000]))
                plan = plan or bool(PLAN.search(prompt[:4000]))
        if record.get('type') == 'user':
            refused += refused_launches(record)
        if record.get('type') != 'assistant':
            continue
        for block in blocks(record, 'tool_use'):
            name, args = block.get('name') or '', block.get('input') or {}
            tool = name.split('__')[-1] if name.startswith('mcp__') else name
            if name == 'Read':
                invoked = invoked or 'dev-process-lite' in str(args.get('file_path', ''))
            elif name in ('Edit', 'Write'):
                invoked = invoked or str(args.get('file_path', '')).endswith('overseer.md')
            elif name == 'Skill':
                skill = str(args.get('skill') or '')
                invoked = invoked or 'dev-process' in skill or skill == 'assess-run'
            elif name in ('Agent', 'Task'):
                deleg += args.get('subagent_type') not in NOT_IMPLEMENTING
            elif name.startswith('mcp__t3-code__'):
                deleg += tool in ('delegate_task', 'create_threads', 't3_thread_launch')
                prs += tool == 'pull_request_create'
            elif name.startswith('mcp__kanban__') and tool == 'claim_ticket':
                claims.add(str(args.get('ticket') or args.get('ticket_key') or args.get('key')))
            elif name.startswith('mcp__kanban__') and tool == 'create_ticket':
                tickets += 1
                if in_wrapup:
                    wrapup_tickets += 1
                    with_reason += has_reason(args)
            elif name == 'Bash':
                command = str(args.get('command', ''))
                prs += 'gh pr create' in command
                deleg += bool(re.search(r'\bcodex\s+exec\b', command))
                deleg += bool(re.search(r'\bclaude\s+(-p|--print)\b', command))
                invoked = invoked or ('dev-process-lite' in command and bool(PROCESS_FILE.search(command)))
    if start is None:
        return None
    reasons = [name for name, hit in (
        ('deleg', deleg >= 2), ('prs', prs >= 2), ('claims', len(claims) >= 2),
        ('plan', plan or len(keys) >= 2)) if hit]
    return dict(
        id=sid or os.path.basename(path)[:-6], repo=repo_of(cwd), kind=session_kind(first, cwd, entry, prompts),
        entry=entry, start=start, end=end, user_prompts=users, delegations=deleg, pr_creates=prs,
        claims=len(claims), tickets_created=tickets, wrapups=wrapups, wrapup_tickets=wrapup_tickets,
        wrapup_tickets_with_reason=with_reason, refused_launches=refused, multi=reasons, invoked=invoked)


def scan_codex(path, in_range):
    """Facts of one rollout. It is in the range by its first record; its
    wrap-ups count by their own time, like those of a Claude session."""
    sid = model = stamp = cwd = None
    review = in_wrapup = False
    wrapups = wrapup_tickets = with_reason = 0
    refusals = []
    with open(path, errors='replace') as handle:
        for line in handle:
            # A command's output is read only when it may hold a refusal: most of a rollout is output.
            if not any(key in line for key in ('"session_meta"', '"turn_context"', '"thread_settings_applied"',
                                               'ReviewMode', 'review_mode', '"UserMessage"', '"McpToolCall"',
                                               'is not a model id')):
                continue
            try:
                record = json.loads(line)
            except ValueError:
                continue
            payload = record.get('payload')
            if not isinstance(payload, dict):
                continue
            stamp = stamp or record.get('timestamp')
            kind = payload.get('type')
            if record.get('type') == 'session_meta':
                sid = sid or payload.get('id')
                cwd = cwd or payload.get('cwd')
            elif record.get('type') == 'turn_context':
                model = model or payload.get('model')
            elif kind == 'thread_settings_applied':
                model = model or (payload.get('thread_settings') or {}).get('model')
            elif kind in ('entered_review_mode', 'exited_review_mode'):
                review = True
            elif kind == 'item_completed':
                item = payload.get('item') or {}
                review = review or item.get('type') in ('EnteredReviewMode', 'ExitedReviewMode')
                now = in_range(record.get('timestamp') or '')
                if item.get('type') == 'UserMessage':
                    text = text_of(item.get('content')).strip()
                    if text and not text.startswith('<'):
                        in_wrapup = bool(WRAPUP.search(text[:200]))
                        wrapups += in_wrapup and now
                elif (item.get('type') == 'McpToolCall' and in_wrapup and now and 'kanban' in str(item.get('server'))
                      and str(item.get('tool')).split('__')[-1] == 'create_ticket'):
                    wrapup_tickets += 1
                    with_reason += has_reason(item['arguments'] if isinstance(item.get('arguments'), dict) else {})
                elif (item.get('type') == 'CommandExecution' and now
                      and REFUSED.search(str(item.get('aggregated_output') or ''))):
                    refusals.append(str(item.get('id') or record.get('timestamp')))
    sid = sid or os.path.basename(path)
    return dict(id=sid, repo=repo_of(cwd), in_range=in_range(stamp or ''), review=review,
                broken=bool(model) and not MODEL_ID.fullmatch(model), wrapups=wrapups,
                wrapup_tickets=wrapup_tickets, wrapup_tickets_with_reason=with_reason,
                refused_launches=[f'{sid}:{call}' for call in refusals])


def cmd_collect(args):
    in_range = lambda stamp: args.since <= stamp[:10] <= args.until
    floor = datetime.combine(date.fromisoformat(args.since) - timedelta(days=1), datetime.min.time()).timestamp()

    def files(root):
        root = os.path.expanduser(root)
        if not os.path.isdir(root):
            fail(f'no such directory: {root}')
        found = glob.glob(os.path.join(glob.escape(root), '**', '*.jsonl'), recursive=True)
        return root, [f for f in sorted(found) if os.path.getmtime(f) >= floor]

    root, paths = files(args.claude_projects)
    sessions, skipped, sub_refused, subagents = [], Counter(), {}, 0
    for path in paths:
        relative = os.path.relpath(path, root)
        if 'dev-process-canary' in relative:
            continue
        if relative.count(os.sep) > 1:
            subagents += 1
            refused = sum(refused_launches(r) for r in records(path)
                          if r.get('type') == 'user' and in_range(r.get('timestamp') or ''))
            if refused:
                sub_refused[os.path.basename(path)[:-6]] = refused
            continue
        facts = scan_claude(path, in_range)
        if facts is None:
            skipped['out_of_range'] += 1
        elif facts['kind'] in ('distiller', 'empty', 'probe'):
            skipped[facts['kind']] += 1
        else:
            sessions.append(facts)

    _, paths = files(args.codex_sessions)
    scanned = [scan_codex(p, in_range) for p in paths]
    rollouts = [r for r in scanned if r['in_range']]
    wrapup_keys = ('id', 'repo', 'wrapups', 'wrapup_tickets', 'wrapup_tickets_with_reason')
    emit(dict(
        schema=f'{SCHEMA}/collect@2', host=platform.node(), since=args.since, until=args.until,
        claude=dict(sessions=sessions, skipped=dict(skipped), subagent_files=subagents,
                    subagent_refused_launches=sub_refused),
        codex=dict(rollouts=len(rollouts), review_rollouts=sum(1 for r in rollouts if r['review']),
                   broken_model_ids=sorted(r['id'] for r in rollouts if r['broken'] and r['review']),
                   broken_model_rollouts=sum(1 for r in rollouts if r['broken']),
                   refused_launches=sorted(call for r in scanned for call in r['refused_launches']),
                   wrapup_sessions=[{k: r[k] for k in wrapup_keys} for r in scanned if r['wrapups']])))


# --- prs -----------------------------------------------------------------------

LOCK = re.compile(
    r'(^|/)(package-lock\.json|pnpm-lock\.yaml|go\.sum|.*\.lock)$|\.g\.dart$|\.freezed\.dart$|\.mocks\.dart$|'
    r'\.min\.(js|css)$|(^|/)(dist|build|generated|__generated__)/|\.snap$|\.svg$')
DOCS = re.compile(r'\.(md|mdx|txt|rst)$|(^|/)docs?/|(^|/)LICENSE', re.I)
FOLLOW_UP = re.compile(r'follow-?up|review-?fix|post-?merge|fixup|hotfix|address(es|ed)? review', re.I)
CHAIN_IGNORE = re.compile(r'(^|/)(CHANGELOG\.md|README\.md|CLAUDE\.md|AGENTS\.md)$')
REVIEW_SECTION = re.compile(
    r'^#+ *(?:Independent review|Codex review|Review)\s*$(.*?)(?=^#+ |\Z)', re.I | re.M | re.S)
REVIEW_NONE = re.compile(
    r'no independent review|review skipped|skipped the review|not reviewed|without (an )?independent review|'
    r'no review\b|review: none|none \(docs|docs[- ]only[,:]? no review', re.I)
REVIEW_PENDING = re.compile(
    r'pending \(codex\)|to be filled after|^\s*- \[ \] (independent )?codex review', re.I | re.M)
REVIEW_DONE = re.compile(r'findings?|no findings|round 1', re.I)
REVIEW_CONTEXT = re.compile(
    r'independent review|review-by-harness|review[- ]only|reviewed|review\b|round 1|findings?', re.I)
REVIEWERS = (
    ('codex', re.compile(r'\bcodex\b|gpt-6|\bsol\b|\bastra\b', re.I)),
    ('claude', re.compile(
        r'\bopus\b|\bfable\b|fresh-context .{0,20}review|claude (code )?review|--harness claude', re.I)),
    ('antigravity', re.compile(r'antigravity|gemini|\bneon\b', re.I)),
    ('cursor', re.compile(r'--harness cursor|cursor review|cursor-agent', re.I)),
)
# The line the merge gate reads, "Reviewed: <harness> <model> @ <commit>", by
# the rules of configs/claude/hooks/dev-process-gate.sh, without its check that
# the commit is on the branch.
RECORD_LINE = re.compile(r'^(?:>[ \t]*)*(?:[-*+][ \t]+)?[*_]*Reviewed[*_]*:[ \t*_]*(.*)$', re.I | re.M)
RECORD = re.compile(r'`?([a-z]{1,30})[^@<>\n]*@[ \t]*`?[0-9a-f]{7,40}`?[ \t.*_]*', re.I)
RECORD_EMPTY = re.compile(r'[\W_]*(?:(?:none|n/a|tbd|tba|todo|pending|not yet|nobody|no one|unknown|unassigned)\b'
                          r'|na\s*$|<|$)', re.I)
RECORD_ALIAS = {'agy': 'antigravity'}
TOKEN = re.compile(r'(gh[pousr]_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}|eyJ[A-Za-z0-9_-]{20,}|'
                   r'[A-Za-z0-9_-]{40,})')
PR_FIELDS = ('number,title,headRefName,baseRefName,createdAt,mergedAt,state,additions,deletions,'
             'changedFiles,files,body,author,comments,reviews')
FOLLOW_UP_DAYS = 1
QUICK_CLOSE_DAYS = 2
# GitHub answers a large PR query with a 502 now and then; the same query passes a moment later.
TRANSIENT = re.compile(r'HTTP 5\d\d|timed? ?out|connection reset|unexpected EOF', re.I)
GH_ATTEMPTS = 3
GH_RETRY_SECONDS = 15


def gh(*argv):
    for attempt in range(1, GH_ATTEMPTS + 1):
        run = subprocess.run(['gh', *argv], capture_output=True, text=True)
        if not run.returncode:
            return json.loads(run.stdout)
        if attempt == GH_ATTEMPTS or not TRANSIENT.search(run.stderr):
            fail(f'gh {" ".join(argv[:4])} failed: {run.stderr.strip()[:200]}')
        print(f'metrics.py: gh {" ".join(argv[:4])} failed, attempt {attempt} of {GH_ATTEMPTS}', file=sys.stderr)
        time.sleep(GH_RETRY_SECONDS * attempt)


def load_review_settings(path):
    path = path or os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'routes.default.json')
    try:
        with open(path) as handle:
            settings = json.load(handle)['review']
        return {k: [p.lower() for p in v] if isinstance(v, list) else int(v) for k, v in settings.items()}
    except (OSError, ValueError, KeyError) as error:
        fail(f'cannot read the review settings in {path}: {error}')


def tier_of(files, settings, unlisted=0):
    """The tier that review-by-harness/tier.sh prints for (path, lines) pairs,
    and whether a path needs a review at any size. `unlisted` lines belong to
    files past GitHub's first 100 and count as code."""
    matches = lambda path, key: any(fnmatch.fnmatchcase(path, p) for p in settings[key])
    code, sensitive_lines, needs_review = unlisted, 0, False
    for path, lines in files:
        lower = path.lower()
        forced = path == '.dev-process/routes.json' or path.rsplit('/', 1)[-1] == '.gitattributes'
        sensitive = forced or matches(lower, 'sensitive')
        needs_review = needs_review or sensitive or matches(lower, 'docs_review')
        ignored = not forced and matches(lower, 'ignore')
        plain = not forced and matches(lower, 'docs') and not matches(lower, 'docs_as_code')
        if not ignored and not plain:
            code += lines
        if sensitive and not ignored:
            sensitive_lines += lines
    if code >= settings['council_lines'] or sensitive_lines >= settings['sensitive_council_lines']:
        return 'council', needs_review
    if code > settings['none_max_lines'] or needs_review:
        return 'single', needs_review
    return 'none', needs_review


def visible(body):
    """The body without HTML comments and fenced code, as the merge gate reads it."""
    body = re.sub(r'(?s)<!--.*?-->', '', body.replace('\r\n', '\n'))
    item = r'(?:(?:[-*+]|\d+[.)])[ \t]+)?'
    return re.sub(r'(?ms)^(?:[ \t]*%s(`{3,}|~{3,}).*?(?:^[ \t]*\1[`~]*[ \t]*$|\Z)'
                  r'|[ \t]*>[ \t>]*%s(`{3,}|~{3,}).*?(?:^[ \t]*>[ \t>]*\2[`~]*[ \t]*$|\Z))' % (item, item),
                  '', body)


def recorded_reviewers(body):
    """The harness of each filled "Reviewed:" line of the body."""
    found = []
    for line in RECORD_LINE.finditer(visible(body)):
        match = None if RECORD_EMPTY.match(line.group(1)) else RECORD.fullmatch(line.group(1).strip())
        if match:
            found.append(RECORD_ALIAS.get(match.group(1).lower(), match.group(1).lower()))
    return list(dict.fromkeys(found))


def review_state(body, extra):
    match = REVIEW_SECTION.search(body)
    section = match.group(1) if match else ''
    text = body + '\n' + extra
    who = [name for name, pattern in REVIEWERS
           if any(REVIEW_CONTEXT.search(text[max(0, m.start() - 200):m.end() + 200])
                  for m in pattern.finditer(text))]
    recorded = recorded_reviewers(body)
    if recorded:
        return 'reviewed', who + [h for h in recorded if h not in who]
    pending = bool(REVIEW_PENDING.search(section or body)) and not extra.strip()
    none = bool(REVIEW_NONE.search(section or body))
    if who and not none and not (pending and not REVIEW_DONE.search(section)):
        return 'reviewed', who
    return ('pending', who) if pending and not none else ('none', [])


def tables(text):
    """Markdown tables as lists of {lower-cased header: cell}."""
    rows, header, out = [], None, []
    for line in text.splitlines() + ['']:
        line = line.strip()
        if not line.startswith('|'):
            if header and rows:
                out.append(rows)
            header, rows = None, []
            continue
        cells = [c.strip() for c in re.split(r'(?<!\\)\|', line.strip('|'))]
        if header is None:
            header = [c.lower() for c in cells]
        elif not all(re.fullmatch(r':?-+:?', c) for c in cells):
            rows.append(dict(zip(header, cells + [''] * (len(header) - len(cells)))))
    return out


PLACEHOLDER = re.compile(r'(tbd|tba|todo|none|n/?a|pending|unknown|later)\W*', re.I)
COMMIT = re.compile(r'[0-9a-f]{7,40}\b', re.I)


def score_row(row):
    """A score row needs a reviewer and a head that looks like a commit."""
    reviewer = (row.get('reviewer') or '').strip('`* ')
    head = (row.get('head') or '').strip('`* ')
    return bool(re.search(r'[A-Za-z]', reviewer)) and not PLACEHOLDER.fullmatch(reviewer) and bool(COMMIT.match(head))


def review_part(body):
    """(start, end) of the PR body's "Independent review" part, without its heading, or None."""
    match = re.search(r'^(#+) *Independent review\b.*$', body, re.I | re.M)
    if not match:
        return None
    stop = re.search(r'^#{1,%d} ' % len(match.group(1)), body[match.end():], re.M)
    return match.end(), match.end() + stop.start() if stop else len(body)


def header_cells(line):
    return [c.strip().lower() for c in re.split(r'(?<!\\)\|', line.strip().strip('|'))]


def without_score_tables(body):
    """The body without the score tables of its "Independent review" part.
    Only score_row decides whether such a table is a review; the word match
    would take a reviewer named in an unfilled row as one."""
    part = review_part(body)
    if not part:
        return body
    kept, table = [], []
    for line in body[part[0]:part[1]].splitlines(keepends=True) + ['']:
        if line.strip().startswith('|'):
            table.append(line)
            continue
        cells = header_cells(table[0]) if table else []
        if not ('reviewer' in cells and 'head' in cells):
            kept += table
        table = []
        kept.append(line)
    return body[:part[0]] + ''.join(kept) + body[part[1]:]


def review_tables(body):
    """(score rows, finding rows) of the PR body's "Independent review" part."""
    part = review_part(body)
    if not part:
        return [], []
    scores, findings = [], []
    for table in tables(body[part[0]:part[1]]):
        if 'reviewer' in table[0] and 'head' in table[0]:
            scores += [row for row in table if score_row(row)]
        elif any(k in table[0] for k in ('seat', 'seats')) and any(k in table[0] for k in ('sev', 'severity')):
            findings += table
    return scores, findings


def number(cell):
    match = re.search(r'\d+', cell or '')
    return int(match.group()) if match else 0


def council_of(body):
    """None without a council, else whether the second seat reported a P0, P1
    or P2 that the first did not: yes, no or unclear."""
    scores, findings = review_tables(body)
    pair = None
    for i, first in enumerate(scores):
        for second in scores[i + 1:]:
            same_head = first['head'].strip('` ')[:7] == second['head'].strip('` ')[:7] != ''
            if same_head and first.get('round') == second.get('round') and first['reviewer'] != second['reviewer']:
                pair = pair or (first, second)
    if not pair:
        return None
    names = [set(re.findall(r'[a-z]{3,}', row['reviewer'].lower())) for row in pair]
    one, two = names[0] - names[1], names[1] - names[0]
    named = lambda row, words: any(w in re.findall(r'[a-z]+', (row.get('seat') or row.get('seats') or '').lower())
                                   for w in words)
    if any(named(r, one | two) for r in findings):
        for row in findings:
            severity = row.get('sev') or row.get('severity') or ''
            declined = re.match(r'\W*(declined|rejected|not real|false)', row.get('disposition') or '', re.I)
            if named(row, two) and not named(row, one) and re.search(r'P[012]', severity) and not declined:
                return 'yes'
        return 'no'
    p1 = [number(row.get('p0/p1', row.get('p1'))) for row in pair]
    p2 = [number(row.get('p2')) for row in pair]
    if p1[1] > p1[0] or p2[1] > p2[0]:
        return 'yes'
    return 'no' if p1[1] + p2[1] == 0 else 'unclear'


def when(text):
    return datetime.strptime(text, '%Y-%m-%dT%H:%M:%SZ') if text else None


def pr_facts(repo, pr, settings):
    files = pr.get('files') or []
    paths = [f['path'] for f in files]
    total = pr['additions'] + pr['deletions']
    truncated = len(files) < pr['changedFiles']
    listed = [(f['path'], f['additions'] + f['deletions']) for f in files]
    unlisted = max(0, total - sum(n for _, n in listed)) if truncated else 0
    lines = unlisted + sum(n for path, n in listed if not LOCK.search(path))
    tier, needs_review = tier_of(listed, settings, unlisted)
    body, title, head = pr.get('body') or '', pr['title'], pr['headRefName']
    extra = '\n'.join((x.get('body') or '') for k in ('comments', 'reviews') for x in pr.get(k) or [])
    state, who = review_state(without_score_tables(body), extra)
    scores, _ = review_tables(body)
    known = [name for name, pattern in REVIEWERS if name in who or any(pattern.search(r['reviewer']) for r in scores)]
    who = known + [name for name in who if name not in known]
    author = pr.get('author') or {}
    login = author.get('login') or ''
    bot = bool(author.get('is_bot') or login.startswith('app/') or re.match(r'(renovate|dependabot)/', head))
    release = bool(re.match(r'(chore: )?release\b', title, re.I)
                   or (head in ('develop', 'test', 'dev', 'staging') and pr['baseRefName'] in ('main', 'master')))
    return dict(
        repo=repo, number=pr['number'], title=TOKEN.sub('[redacted]', title)[:80], state=pr['state'],
        head=TOKEN.sub('[redacted]', head)[:120], base=pr['baseRefName'], created=pr['createdAt'],
        merged=pr.get('mergedAt'), lines=lines, changed_files=pr['changedFiles'], bot=bot, release=release,
        docs_only=bool(paths) and not truncated and all(DOCS.search(p) for p in paths),
        tier=tier, needs_review_at_any_size=needs_review,
        review='reviewed' if scores else state, reviewers=who, review_rows=len(scores), council=council_of(body),
        ticket_keys=sorted(set(TICKET_KEY.findall(title + ' ' + head.upper()))),
        follow_up_by_name=bool(FOLLOW_UP.search(title + ' ' + head)), _paths=set(paths))


def mark_follow_ups(prs):
    """The strict rule: at most 200 lines, and at least half of the files were
    in a PR of the same repo that merged in the 24 hours before."""
    for pr in prs:
        own = {p for p in pr['_paths'] if not CHAIN_IGNORE.search(p) and not LOCK.search(p)}
        created = when(pr['created'])
        pr['follow_up_of'] = []
        for other in prs:
            merged = when(other['merged'])
            if other is pr or other['repo'] != pr['repo'] or not merged:
                continue
            shared = own & other['_paths']
            if (created - timedelta(hours=24) <= merged <= created and shared and pr['lines'] <= 200
                    and len(shared) >= 0.5 * len(own)):
                pr['follow_up_of'].append(other['number'])
        pr['follow_up'] = bool(pr['follow_up_of']) or pr['follow_up_by_name']


def repos_to_ask(owner, searches):
    """The owner's repos that hold a PR of one of the searches. A PR opened in
    the range can come from a branch pushed long before, so the push date of a
    repo says nothing. Past the search limit every repo is asked."""
    names = set()
    for search in searches:
        found = gh('search', 'prs', '--owner', owner, '--limit', '1000', '--json', 'repository', '--', *search.split())
        if len(found) >= 1000:
            return sorted(r['name'] for r in gh('repo', 'list', owner, '--limit', '1000', '--json', 'name'))
        names.update(r['repository']['name'] for r in found)
    return sorted(names)


def guarded_facts(repo, row, settings, notes):
    """pr_facts, but a PR whose text breaks the parser is counted without that
    text, and one that still breaks it is left out; both get a note."""
    try:
        return pr_facts(repo, row, settings)
    except Exception as error:
        cause = type(error).__name__
    try:
        facts = pr_facts(repo, dict(row, body='', comments=[], reviews=[]), settings)
    except Exception as error:
        notes.append(f'{repo}#{row.get("number")}: left out, its data could not be read ({type(error).__name__})')
        return None
    notes.append(f'{repo}#{facts["number"]}: counted without its body, comments and reviews ({cause})')
    return facts


def cmd_prs(args):
    settings = load_review_settings(args.settings)
    first = date.fromisoformat(args.since) - timedelta(days=FOLLOW_UP_DAYS)
    last = date.fromisoformat(args.until) + timedelta(days=QUICK_CLOSE_DAYS)
    # The second search finds the older PRs that a follow-up or a quick close in the range can point at.
    searches = f'created:{args.since}..{last}', f'merged:{first}..{last} created:<{args.since}'
    out, outside, active, notes = [], [], [], []
    for repo in repos_to_ask(args.owner, searches):
        rows = {}
        for search in searches:
            found = gh('pr', 'list', '--repo', f'{args.owner}/{repo}', '--state', 'all', '--limit', '1000',
                       '--search', search, '--json', PR_FIELDS)
            if len(found) >= 1000:
                fail(f'{repo}: 1000 PRs or more, which is GitHub\'s search limit; use a shorter range')
            rows.update((row['number'], row) for row in found)
        prs = [p for p in (guarded_facts(repo, row, settings, notes) for row in rows.values()) if p]
        mark_follow_ups([p for p in prs if not p['bot'] and not p['release']])
        kept = [p for p in prs if args.since <= p['created'][:10] <= args.until]
        if kept:
            active.append(repo)
        out += kept
        outside += [{k: p[k] for k in ('repo', 'number', 'created', 'lines', 'ticket_keys')}
                    for p in prs if not args.since <= p['created'][:10] <= args.until]
    for pr in out:
        pr.pop('_paths')
    order = lambda p: (p['created'], p['repo'], p['number'])
    emit(dict(schema=f'{SCHEMA}/prs@1', owner=args.owner, since=args.since, until=args.until, repos=active,
              prs=sorted(out, key=order), outside=sorted(outside, key=order), notes=sorted(notes)))


# --- report ----------------------------------------------------------------------

def load(path, kind, version=1):
    try:
        with open(path) as handle:
            doc = json.load(handle)
    except (OSError, ValueError) as error:
        fail(f'cannot read {path}: {error}')
    if not isinstance(doc, dict) or doc.get('schema') != f'{SCHEMA}/{kind}@{version}':
        fail(f'{path} is not a {SCHEMA}/{kind}@{version} document')
    return doc


def share(part, whole):
    return f'{part} of {whole} ({100 * part / whole:.0f}%)' if whole else f'{part} of {whole}'


# (owner, repo, number) or the bare number of a ticket's own repo.
PR_REF = re.compile(r'(?:(?:https?://)?(?:www\.)?github\.com/)?(?:([\w.-]+)/)?([\w.-]+)(?:/pull/| ?#)(\d+)(?:[/?#]\S*)?'
                    r'|#?(\d+)/?')


def quick_closes(tickets, prs, since, until, owner):
    """(keys of the quickly closed tickets, number of references to a PR that `prs` lacks,
    keys of the tickets that a missing PR leaves open). A reference without an
    owner means one of `owner`'s repos."""
    by_number = {(p['repo'].lower(), p['number']): p for p in prs}
    by_key = defaultdict(list)
    for pr in prs:
        for key in pr['ticket_keys']:
            by_key[key].append(pr)
    hits, missing, unknown = [], 0, []
    for ticket in tickets:
        created, done = ticket['created_at'], ticket.get('done_at')
        if ticket['status'] != 'done' or not since <= created[:10] <= until:
            continue
        hours = (datetime.fromisoformat(done[:19]) - datetime.fromisoformat(created[:19])).total_seconds() / 3600
        if hours > 48:
            continue
        repo, found, lacking = ticket['repo'].lower(), {}, 0
        for ref in ticket.get('pr_refs') or []:
            match = PR_REF.fullmatch(str(ref).strip())
            pr = (match and (match.group(1) or owner).lower() == owner.lower()
                  and by_number.get(((match.group(2) or repo).lower(), int(match.group(3) or match.group(4)))))
            if pr:
                found[pr['repo'], pr['number']] = pr
            else:
                lacking += 1
        missing += lacking
        for pr in by_key.get(ticket['key'], []):
            if pr['repo'].lower() == repo:
                found[pr['repo'], pr['number']] = pr
        sizes = [pr['lines'] for pr in found.values()]
        # A PR of unknown size may be the small one or one above 200; only a known one above 200 decides.
        if lacking and max(sizes, default=0) <= 200:
            unknown.append(ticket['key'])
        elif sizes and min(sizes) <= 50 and max(sizes) <= 200:
            hits.append(ticket['key'])
    return hits, missing, unknown


def cmd_report(args):
    collects = [load(p, 'collect', 2) for p in args.collect]
    pr_doc = load(args.prs, 'prs')
    ticket_doc = load(args.tickets, 'tickets') if args.tickets else None
    for ticket in (ticket_doc or {}).get('tickets') or []:
        for field in ('key', 'repo', 'status', 'created_at'):
            if not ticket.get(field):
                fail(f'{args.tickets}: ticket {ticket.get("key") or "without a key"} has no {field}')
        if ticket['status'] == 'done' and not ticket.get('done_at'):
            fail(f'{args.tickets}: {ticket["key"]} is done but has no done_at')
    windows = {(d['since'], d['until']) for d in [*collects, pr_doc]}
    if len(windows) != 1:
        fail('the inputs cover different ranges: ' + ', '.join(' to '.join(w) for w in sorted(windows)))
    since, until = windows.pop()
    weeks = ((date.fromisoformat(until) - date.fromisoformat(since)).days + 1) / 7
    per_week = lambda n: f'{n / weeks:.1f} a week'

    seen, hosts = set(), []
    for doc in collects:
        sessions = []
        for s in doc['claude']['sessions']:
            if s['id'] not in seen and s['kind'] == 'main' and s['user_prompts']:
                seen.add(s['id'])
                sessions.append(s)
        hosts.append((doc['host'], sessions))
    all_sessions = [s for _, sessions in hosts for s in sessions]
    wrapup_hosts, codex_ran = [], 0
    for (host, sessions), doc in zip(hosts, collects):
        codex = []
        for s in doc['codex'].get('wrapup_sessions') or []:
            if s['id'] not in seen:
                seen.add(s['id'])
                codex.append(s)
        codex_ran += len(codex)
        wrapup_hosts.append((host, sessions + codex))

    def by_host(select, hit, groups=hosts):
        return '; '.join(f'{host} {share(sum(1 for s in ss if select(s) and hit(s)), sum(1 for s in ss if select(s)))}'
                         for host, ss in groups)

    rows, notes = [], []

    def metric(name, baseline, target, measured, kind, how):
        rows.append((name, baseline, target, measured))
        notes.append(f'- **{name}** ({kind}): {how}')

    ran = [s for _, sessions in wrapup_hosts for s in sessions if s['wrapups']]
    filed = [s for s in ran if s['wrapup_tickets']]
    made, reasoned = (sum(s[k] for s in ran) for k in ('wrapup_tickets', 'wrapup_tickets_with_reason'))
    metric('Wrap-up sessions that file a ticket', '38 of 75 (desktop)', 'under 10%, each with a reason',
           f'{share(len(filed), len(ran))}; {made} tickets, {reasoned} with a reason', 'mechanical; the reason is heuristic',
           'a session counts when `create_ticket` is called between a `/wrapup` or `$wrapup` prompt and the next '
           f'prompt, in Claude Code or Codex ({codex_ran} Codex sessions). A ticket has a reason when its first body '
           'line or its `reason` field names one. By host: '
           + by_host(lambda s: s['wrapups'], lambda s: s['wrapup_tickets'], wrapup_hosts) + '.')

    if ticket_doc:
        closes, missing, unknown = quick_closes(
            ticket_doc.get('tickets') or [], pr_doc['prs'] + pr_doc['outside'], since, until, pr_doc['owner'])
        measured = f'{len(closes)} ({per_week(len(closes))})'
    else:
        closes, missing, unknown, measured = [], 0, [], 'not measured (no --tickets)'
    metric('Tickets closed within 48 h by a PR of 50 lines or fewer', '47 (6.9 a week)', 'under 5', measured,
           'mechanical; the link is heuristic',
           'tickets created in the range and done within 48 hours, linked to a PR by a reference or by the key in the '
           'PR title or branch, with one PR of 50 lines or fewer and none above 200. The PR itself may be created '
           f'outside the range. {missing} references name a PR that the `prs` file does not hold. {len(unknown)} '
           'tickets with such a reference are left out: no PR of theirs is known to be above 200 lines, so the rule '
           'cannot decide them.')

    prs = [p for p in pr_doc['prs'] if not p['bot'] and not p['release']]
    bots = sum(1 for p in pr_doc['prs'] if p['bot'])
    week_of = lambda d: tuple(d.isocalendar())[:2]
    week_counts = Counter(week_of(date.fromisoformat(p['created'][:10])) for p in prs)
    week_order = sorted({week_of(date.fromisoformat(since) + timedelta(days=i)) for i in range(round(weeks * 7))})
    two_years = week_order[0][0] != week_order[-1][0]
    week_name = lambda week: ('%d-W%02d' % week) if two_years else 'W%02d' % week[1]
    metric('PRs per week (bots and release PRs left out)', 'about 100', 'about 50', f'{len(prs) / weeks:.0f}',
           'mechanical',
           f'{len(prs)} PRs created in {weeks:.1f} weeks ({bots} bot and {len(pr_doc["prs"]) - bots - len(prs)} release '
           'PRs left out). Per ISO week: '
           + ', '.join(f'{week_name(w)} {week_counts[w]}' for w in week_order) + '.')
    metric('PRs of 50 lines or fewer', '32%', 'under 15%', share(sum(1 for p in prs if p['lines'] <= 50), len(prs)),
           'mechanical', 'added plus deleted lines, without lockfiles and generated files.')
    docs = [p for p in prs if p['docs_only']]
    metric('Docs-only PRs', '15%', 'under 5%', share(len(docs), len(prs)), 'mechanical',
           'every file is Markdown or text, or lies under a docs folder. Specs and plans count here.')
    follow = [p for p in prs if p['follow_up']]
    metric('Follow-up PRs within 24 h', '25%', 'under 10%', share(len(follow), len(prs)), 'heuristic',
           'at most 200 lines and at least half of its files in a PR of the repo merged in the 24 hours before, or a '
           f'follow-up word in the title or branch ({sum(1 for p in follow if not p["follow_up_of"])} by name only).')
    reviewed = lambda group: sum(1 for p in group if p['review'] == 'reviewed')
    big = [p for p in prs if p['lines'] >= 200]
    owed = [p for p in big if p['tier'] != 'none']
    metric('PRs of 200 lines or more with a recorded review', '64 to 72%', '100%, or waived by the owner',
           share(reviewed(big), len(big)), 'heuristic',
           'the PR body has a line "Reviewed: <harness> <model> @ <commit>" (the commit is not checked) or a score '
           'table, or the body, a comment or a GitHub review names a reviewer next to a review word. '
           'A review that only a transcript shows is missed, and a waiver counts as no review. Without PRs of '
           f'tier none: {share(reviewed(owed), len(owed))}.')
    plain = [p for p in docs if p['tier'] == 'none']
    metric('Docs-only PRs reviewed', '29%', 'specs and public text only', share(reviewed(docs), len(docs)), 'heuristic',
           f'same review rule. Of the reviewed ones {reviewed(plain)} are plain docs that need no review (tier none).')
    broken = {i for d in collects for i in d['codex']['broken_model_ids']}
    refusals, codex_refusals = {}, set()
    for doc in collects:
        refusals.update({s['id']: s['refused_launches'] for s in doc['claude']['sessions']})
        refusals.update(doc['claude']['subagent_refused_launches'])
        codex_refusals.update(doc['codex']['refused_launches'])
    refused = sum(refusals.values()) + len(codex_refusals)
    metric('Failed review launches', '26 (3.8 a week)', '0',
           f'{len(broken) + refused} ({per_week(len(broken) + refused)})', 'mechanical',
           f'{len(broken)} Codex rollouts whose model is not a model id (the baseline counts only these), plus {refused} '
           f'launches that `run.sh` refused for that reason ({len(codex_refusals)} of them in Codex sessions). A '
           'refusal in a background log that nobody read is missed. '
           'By host: ' + '; '.join(f'{d["host"]} {len(d["codex"]["broken_model_ids"])}' for d in collects) + '.')
    multi = [s for s in all_sessions if s['multi']]
    metric('Multi-task sessions that invoked the process', '25 of 104 (24%)', 'comparison only',
           share(sum(1 for s in multi if s['invoked']), len(multi)), 'heuristic',
           'multi-task: two delegations, two PRs, two claimed tickets or a batch prompt. Invoked: the skill was loaded '
           f'or its files were read. {len(all_sessions)} interactive sessions. By host: '
           + by_host(lambda s: s['multi'], lambda s: s['invoked']) + '.')
    tiers = Counter(p['tier'] for p in prs)
    metric('PRs per review tier', 'none 23%, single 59%, council 18%', 'none set',
           ', '.join(f'{t} {100 * tiers[t] / len(prs):.0f}%' if prs else f'{t} 0' for t in ('none', 'single', 'council')),
           'mechanical',
           'the rules of `tier.sh` on the PR file list, with the lists and thresholds of `routes.default.json`. The '
           'baseline used an older rule (any Markdown is docs). A repo\'s own `.dev-process/routes.json` and the old '
           'path of a rename are not read, and a binary file counts as zero lines.')
    councils = [p for p in prs if p['council']]
    extra = Counter(p['council'] for p in councils)
    metric('Council PRs where the second seat added a P1 or P2', 'one parallel case', 'keep the seat at 30% or more of 20',
           f'{share(extra["yes"], len(councils))}; {extra["unclear"]} unclear', 'heuristic, a rough count',
           'two reviewers on one head in the "Independent review" table of the PR body. A findings table whose seat '
           'column names one of them decides; without one a higher P1 or P2 count of the second seat is a yes, no P1 or '
           'P2 is a no and anything else is unclear. The row order says who is second. Declined findings are left out '
           'only where the findings table says so.')

    print(f'# Dev process metrics, {since} to {until}\n')
    print('| Metric | Baseline | Target | Measured |\n|---|---|---|---|')
    for row in rows:
        print('| ' + ' | '.join(row) + ' |')
    print('\n## How each one was counted\n')
    print('\n'.join(notes))
    names = lambda group: ', '.join(f'{p["repo"]}#{p["number"]}' for p in group) or 'none'
    print('\n## Cases to look at\n')
    print('- 200 lines or more, tier single or council, no recorded review: '
          + names(p for p in owed if p['review'] != 'reviewed'))
    print('- Plain docs that were reviewed: ' + names(p for p in plain if p['review'] == 'reviewed'))
    print('- Council PRs: ' + (', '.join(f'{p["repo"]}#{p["number"]} {p["council"]}' for p in councils) or 'none'))
    print('- Tickets closed within 48 h by a small PR: ' + (', '.join(sorted(closes)) or 'none'))
    print('- Tickets closed within 48 h that name a PR missing from `prs`, not counted: '
          + (', '.join(sorted(unknown)) or 'none'))
    print('- PRs that `prs` could not read in full: ' + ('; '.join(pr_doc.get('notes') or []) or 'none'))


def main():
    parser = argparse.ArgumentParser(description='Dev process metrics; see README.md in this folder.')
    sub = parser.add_subparsers(dest='command', required=True)

    def ranged(name, text):
        command = sub.add_parser(name, help=text)
        command.add_argument('--since', type=day, required=True, help='first day, UTC')
        command.add_argument('--until', type=day, required=True, help='last day, UTC, included')
        return command

    collect = ranged('collect', 'facts from the session transcripts on this host')
    collect.add_argument('--claude-projects', default='~/.claude/projects')
    collect.add_argument('--codex-sessions', default='~/.codex/sessions')
    prs = ranged('prs', 'facts from GitHub pull requests, through gh')
    prs.add_argument('--owner', default='vossiman')
    prs.add_argument('--settings', help='routes file with the review lists (default: the deployed one)')
    report = sub.add_parser('report', help='the Markdown table')
    report.add_argument('--collect', nargs='+', required=True, metavar='FILE')
    report.add_argument('--prs', required=True, metavar='FILE')
    report.add_argument('--tickets', metavar='FILE')
    args = parser.parse_args()
    if args.command != 'report' and args.since > args.until:
        fail('--since is after --until')
    {'collect': cmd_collect, 'prs': cmd_prs, 'report': cmd_report}[args.command](args)


if __name__ == '__main__':
    main()
