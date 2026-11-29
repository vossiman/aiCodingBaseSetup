#!/usr/bin/env python3
"""Read-only local status. Never import updater code or execute MCP servers."""
import concurrent.futures
import datetime
import fnmatch
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time


HOME = Path.home()
STATE = Path(os.environ.get("AICODING_STATE_DIR", HOME / ".local/state/aicoding"))
DATA = Path(os.environ.get("AICODING_DATA_DIR", HOME / ".local/share/aicoding"))
AUTO = STATE / "auto-update"
NOW = time.time()
LOCK_OBSERVATIONS = {}
SLOW_DOWNLOAD_SECONDS = 300


def read(path):
    try:
        return path.read_text().strip()
    except (OSError, UnicodeError):
        return ""


def document(path):
    try:
        value = json.loads(read(path))
        return value if isinstance(value, dict) else {}
    except (ValueError, TypeError):
        return {}


def clean(value):
    return re.sub(r"[\x00-\x1f\x7f-\x9f]", "?", str(value))[:240]


def epoch(value):
    try:
        if isinstance(value, (int, float)) or str(value).isdigit():
            result = float(value)
        else:
            result = datetime.datetime.fromisoformat(str(value).replace("Z", "+00:00")).timestamp()
        return result if math.isfinite(result) else None
    except (ValueError, TypeError, OverflowError):
        return None


def local_time(value):
    stamp = epoch(value)
    if stamp is None or stamp <= 0:
        return "unknown"
    try:
        return datetime.datetime.fromtimestamp(stamp).astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")
    except (ValueError, OverflowError, OSError):
        return "unknown"


def freshness(value):
    stamp = epoch(value)
    if stamp is None:
        return "age unknown"
    age = NOW - stamp
    if age < -60:
        return "timestamp is in the future; check clock"
    age = max(0, int(age))
    if age < 60:
        return "less than a minute ago"
    if age < 3600:
        return f"{age // 60} minutes ago"
    if age < 86400:
        return f"{age // 3600} hours ago"
    return f"{age // 86400} days ago"


def command(args):
    try:
        result = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, timeout=3, text=True)
        return result.stdout.strip() if result.returncode == 0 else ""
    except (OSError, subprocess.TimeoutExpired, UnicodeError):
        return ""


def flock_matches(line, stat):
    # Waiting requests ("->") are not acquired locks. Linux uses hexadecimal
    # device numbers and a decimal inode in both /proc/locks and fdinfo.
    fields = line.split()
    if len(fields) < 8 or fields[1:3] != ["FLOCK", "ADVISORY"]:
        return False
    try:
        major, minor, inode = fields[5].split(":")
        return (int(major, 16), int(minor, 16), int(inode)) == (
            os.major(stat.st_dev), os.minor(stat.st_dev), stat.st_ino)
    except (ValueError, IndexError):
        return False


def lock_held(path):
    # Never probe by acquiring a lock: even a momentary exclusive flock could
    # make an actual updater's nonblocking acquisition skip its scheduled run.
    try:
        expected = path.stat()
    except OSError:
        return False
    key = (expected.st_dev, expected.st_ino)
    if key in LOCK_OBSERVATIONS:
        return LOCK_OBSERVATIONS[key]
    # Inspect all status lock inodes together, so free run/sync locks do not
    # each require another process walk. These are observations for this report.
    candidates = {key: expected}
    for candidate in (AUTO / "run.lock", AUTO / "worker.lock", STATE / "sync.lock"):
        try:
            stat = candidate.stat()
            candidates[(stat.st_dev, stat.st_ino)] = stat
        except OSError:
            continue
    entries = read(Path("/proc/locks")).splitlines()
    observed = {identity: any(flock_matches(line, stat) for line in entries)
                for identity, stat in candidates.items()}
    # A shell's `flock FD` utility exits while the shell retains its open file
    # description. Linux can omit this PID-0 lock from /proc/locks, but the
    # owning descriptor's fdinfo still exposes it. Only read fdinfo after its
    # descriptor inode matches one of our scheduler/update locks.
    try:
        processes = list(Path("/proc").iterdir())
    except OSError:
        processes = []
    for proc in processes:
        if not proc.name.isdigit():
            continue
        try:
            descriptors = list((proc / "fd").iterdir())
        except OSError:
            continue
        for fd in descriptors:
            try:
                stat = fd.stat()
            except OSError:
                continue
            identity = (stat.st_dev, stat.st_ino)
            if identity not in candidates or observed[identity]:
                continue
            info = read(proc / "fdinfo" / fd.name)
            observed[identity] = any(flock_matches(line[5:].strip(), stat)
                                     for line in info.splitlines() if line.startswith("lock:"))
    LOCK_OBSERVATIONS.update(observed)
    return observed[key]


def process(pid, ticks=None):
    if not str(pid).isdigit() or int(pid) <= 1:
        return False
    stat = read(Path(f"/proc/{pid}/stat"))
    fields = stat.rsplit(")", 1)[-1].split()
    return (len(fields) > 19 and fields[0] not in ("Z", "X")
            and (ticks is None or str(ticks) == fields[19]))


def owns_lock(pid, path):
    try:
        expected = path.stat()
        for fd in Path(f"/proc/{pid}/fd").iterdir():
            try:
                actual = fd.stat()
                if (actual.st_dev, actual.st_ino) == (expected.st_dev, expected.st_ino):
                    # fdinfo associates the lock with this open file
                    # description, unlike merely having the same inode open.
                    info = read(Path(f"/proc/{pid}/fdinfo/{fd.name}"))
                    if any(flock_matches(line[5:].strip(), expected)
                           for line in info.splitlines() if line.startswith("lock:")):
                        return True
            except OSError:
                continue
    except OSError:
        pass
    return False


def within(path, root):
    try:
        path.relative_to(root)
        return True
    except ValueError:
        return False


def systemd(unit):
    output = command(["systemctl", "--user", "show", unit, "--no-pager",
                      "--property=LoadState,ActiveState,SubState,NextElapseUSecRealtime,NextElapseUSecMonotonic"])
    return dict(line.split("=", 1) for line in output.splitlines() if "=" in line)


def scheduler():
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        timer_future = pool.submit(systemd, "aicoding-auto-update.timer")
        service_future = pool.submit(systemd, "aicoding-auto-update.service")
        timer, service = timer_future.result(), service_future.result()
    pid = read(AUTO / "worker.pid")
    cmdline = read(Path(f"/proc/{pid}/cmdline")) if pid.isdigit() else ""
    worker = (process(pid) and "aicoding-auto-update" in cmdline
              and "--worker" in cmdline.split("\0") and owns_lock(pid, AUTO / "worker.lock"))
    timer_alive = timer.get("LoadState") == "loaded" and timer.get("ActiveState") == "active"
    timer_installed = timer.get("LoadState") == "loaded"
    if timer_alive:
        print("Scheduler: systemd user timer — alive")
        if worker:
            print("  Attention: a detached fallback worker is also alive")
    elif worker:
        print("Scheduler: detached fallback worker — alive")
    elif timer_installed:
        print(f"Scheduler: systemd user timer — not active ({clean(timer.get('ActiveState', 'unknown'))})")
    elif pid or (AUTO / "worker.lock").exists():
        print("Scheduler: detached fallback worker — not verified alive (dead or stale worker state)")
    else:
        print("Scheduler: not detected; systemd user timer unavailable or not installed")

    running = document(AUTO / "run.json")
    verified_run = (process(running.get("pid"), running.get("start_ticks"))
                    and running.get("start_ticks") is not None and owns_lock(running.get("pid"), AUTO / "run.lock"))
    service_running = (service.get("LoadState") == "loaded"
                       and service.get("ActiveState") in ("active", "activating")
                       and service.get("SubState") in ("running", "start", "start-pre", "start-post"))
    if verified_run or service_running:
        source = running.get("source", "source unknown") if verified_run else "systemd"
        print(f"Update: running ({clean(source)})")
    elif lock_held(AUTO / "run.lock"):
        print("Update: run lock is held; owner could not be verified")
    elif lock_held(STATE / "sync.lock"):
        print("Update: sync/install lock held; activity owner unknown")
    elif running:
        print("Update: not running; interrupted/stale run record remains")
    else:
        print("Update: not running")
    print(f"Last attempt: {local_time(read(AUTO / 'last-attempt'))}")
    completed = document(AUTO / "last-completed.json")
    if completed:
        outcome = {"success": "completed successfully", "deferred": "completed with deferred work",
                   "failed": "failed"}.get(str(completed.get("outcome")), "unknown outcome")
        print(f"Last completed outcome: {outcome} at {local_time(completed.get('completed_at'))} "
              f"({clean(completed.get('source', 'source unknown'))}; exit {clean(completed.get('exit_code', 'unknown'))})")
    else:
        print("Last completed outcome: not recorded")
        legacy = read(AUTO / "last-success")
        if legacy:
            print(f"  Last legacy fallback success: {local_time(legacy)} (later outcomes unknown)")

    due = None
    if timer_alive:
        realtime = timer.get("NextElapseUSecRealtime", "")
        if realtime and realtime != "n/a":
            converted = command(["date", "-d", realtime, "+%s"])
            due = epoch(converted)
        if not due:
            monotonic = timer.get("NextElapseUSecMonotonic", "")
            # systemctl formats monotonic usec values as durations, e.g. 3h 4min 2s.
            # Include systemd's fixed year/month units for long-lived hosts.
            units = {"us": 0.000001, "ms": 0.001, "s": 1, "min": 60,
                     "h": 3600, "d": 86400, "w": 604800,
                     "month": 2629800, "y": 31557600}
            span_part = r"([0-9]+(?:\.[0-9]+)?)(month|us|ms|min|s|h|d|w|y)\b"
            matches = re.findall(span_part, monotonic)
            try:
                if matches and re.sub(span_part, "", monotonic).strip():
                    raise ValueError("unrecognized timer span")
                seconds = (sum(float(n) * units[u] for n, u in matches) if matches
                           else float(monotonic) / 1_000_000)
                if seconds > 0:
                    # The timer uses CLOCK_MONOTONIC (no WakeSystem), which
                    # excludes suspend time; /proc/uptime includes suspension.
                    due = time.time() + seconds - time.monotonic()
            except (ValueError, IndexError):
                pass
    elif worker:
        due = epoch(read(AUTO / "next-due"))
    if due:
        suffix = " — overdue; running or retry/backoff may delay it" if due < NOW else ""
        print(f"Next scheduled run: {local_time(due)}{suffix}")
    else:
        print("Next scheduled run: unknown" if timer_alive or worker else "Next scheduled run: none verified")
        saved = read(AUTO / "next-due")
        if saved and not worker:
            print(f"  Saved fallback due time: {local_time(saved)} (does not prove scheduling)")


TOOLS = [
    ("aicoding", "Blueprint", (), None),
    ("claude", "Claude", ("claude",), None),
    ("codex", "Codex", ("codex",), None),
    ("opencode", "OpenCode", ("opencode",), None),
    ("cursor", "Cursor CLI", ("agent", "cursor-agent"), None),
    ("antigravity", "Antigravity CLI", ("agy",), None),
    ("pi", "Pi", ("pi",), None),
    ("dvw", "dvw", ("dvw",), None),
    ("bw-AICode", "bw-AICode", ("bw", "claude-bw"), None),
    ("ai-usage", "ai-usage", ("ai-usage",), None),
    ("mcp-firecrawl", "Firecrawl MCP", ("firecrawl-mcp",), "firecrawl-mcp"),
    ("mcp-brave", "Brave MCP", ("brave-search-mcp-server",), "@brave/brave-search-mcp-server"),
    ("mcp-context7", "Context7 MCP", ("context7-mcp",), "@upstash/context7-mcp"),
    ("mcp-playwright", "Playwright MCP", ("playwright-mcp",), "@playwright/mcp"),
]


def installed(tool):
    key, label, commands, package = tool
    executable = None
    for name in commands:
        candidate = shutil.which(name)
        if candidate and not str(Path(candidate).resolve()).startswith(os.environ.get("AICODING_WSL_MOUNT_PREFIX", "/mnt/")):
            executable = candidate
            break
    probed = ""
    if executable and not package and key not in ("bw-AICode", "ai-usage", "aicoding"):
        lines = command([executable, "--version"]).splitlines()
        probed = clean(lines[0]) if lines else ""
    active = DATA / "current" / key
    try:
        release = active.resolve(strict=True)
        managed = within(release, (DATA / "versions" / key).resolve()) and active.is_symlink()
    except (OSError, RuntimeError):
        managed = False
    if managed:
        version = (document(release / "node_modules" / package / "package.json").get("version")
                   if package else read(release / ".aicoding-version"))
        if not version:
            version = release.name
        if not package and key not in ("bw-AICode", "ai-usage", "aicoding"):
            effective = f"{probed} (local version probe)" if probed else "effective CLI version unavailable"
            return f"{effective}; selected local release {clean(version)}"
        return f"{clean(version)} (selected local release)"
    if key == "aicoding":
        try:
            stamp = (STATE / "blueprint_commit").read_text().strip()
        except OSError:
            stamp = ""
        if stamp:
            return f"{clean(stamp)} (saved installation stamp; not freshly verified)"
    if key == "bw-AICode":
        vendor = Path(os.environ.get("AICODING_VENDOR_DIR", DATA / "vendor")) / "bw-AICode"
        marker = read(vendor / ".aicoding-version")
        if marker:
            return f"{clean(marker)} (local vendor marker)"
        if (vendor / ".git").is_dir():
            revision = command(["git", "-C", str(vendor), "rev-parse", "--verify", "HEAD"])
            if re.fullmatch(r"[0-9a-f]{40}", revision):
                return f"{revision} (local vendor checkout; working tree may differ)"
            return "installed vendor checkout; revision unavailable"
    if executable:
        if package:
            # Follow npm's executable symlink to metadata, never start an MCP server.
            for parent in list(Path(executable).resolve().parents)[:5]:
                metadata = document(parent / "package.json")
                if metadata.get("name") == package and metadata.get("version"):
                    return f"{clean(metadata['version'])} (local package metadata)"
        elif probed:
            return f"{probed} (local version probe)"
        return "installed; version unavailable"
    return "not detected locally"


FLEET_ROOTS = (".claude", ".codex", ".cursor")
# Tools dvw's fleet probe must report as compatible for every container
# (dvw catalog-service/app/probe.py CAPABILITY_NAMES).
FLEET_CAPABILITIES = ("claude", "codex", "cursor", "mcp-context7", "mcp-playwright")


def self_container_id():
    explicit = os.environ.get("AICODING_SELF_CONTAINER_ID")
    if explicit:
        return explicit
    # Only the actual hostname mount: the root field must end in
    # .../containers/<id>/hostname AND the mount point field must be
    # exactly /etc/hostname. With Docker-in-Docker, mountinfo also lists
    # inner containers' own /containers/<id>/hostname paths mounted at
    # other, inner mount points.
    match = re.search(r"/containers/([0-9a-f]{64})/hostname /etc/hostname ", read(Path(os.environ.get("AICODING_MOUNTINFO", "/proc/self/mountinfo"))))
    return match.group(1) if match else ""


def fleet_proof_path():
    return Path(os.environ.get("AICODING_SHARED_CONSUMERS_FILE", HOME / ".aicodingsetup/fleet/consumer-versions.json"))


def fleet_proof_text(force=False):
    if not force and not any((HOME / name).exists() for name in FLEET_ROOTS):
        return None
    path = fleet_proof_path()
    if not path.exists():
        return "missing (catalog not publishing, or a new container is being checked)"
    proof = document(path)
    roots = proof.get("roots") if isinstance(proof.get("roots"), list) else []
    roots = [r for r in roots if isinstance(r, dict)]
    if not roots:
        return "unreadable"
    me = self_container_id()
    earliest = min((epoch(r.get("expires_at")) or 0) for r in roots)
    if earliest <= NOW:
        return f"expired at {local_time(earliest)}"
    generated, newest = epoch(proof.get("generated_at")), epoch(proof.get("newest_container_started_at"))
    if generated is None or newest is None:
        return "unreadable"
    if generated <= newest:
        return "stale: generated before the newest container start"
    for r in roots:
        consumers = r.get("consumers") if isinstance(r.get("consumers"), list) else []
        if r.get("inventory_complete") is not True:
            verified = sum(1 for c in consumers if isinstance(c, dict) and isinstance(c.get("components"), dict)
                           and all(name in c["components"] for name in FLEET_CAPABILITIES))
            return f"incomplete for {clean(r.get('shared_root'))}: {verified} of {len(consumers)} containers verified"
        lagging = incompatible_consumers(consumers)
        if lagging:
            return f"incompatible for {clean(r.get('shared_root'))}: " + "; ".join(lagging)
        if not me:
            return "not listed: own container id unknown"
        if not any(isinstance(c, dict) and c.get("id") == me for c in consumers):
            return "not listed: this container has not been probed yet"
    return f"valid until {local_time(earliest)}"


FLEET_MINIMUM = {"codex": (0, 148, 0)}


def incompatible_consumers(consumers):
    """Containers that would not read the current shared config; reported, never enforced."""
    found = []
    for consumer in consumers:
        if not isinstance(consumer, dict) or not isinstance(consumer.get("components"), dict):
            continue
        problems = []
        for name, facts in sorted(consumer["components"].items()):
            if not isinstance(facts, dict):
                continue
            if facts.get("config_compatible") is not True:
                problems.append(f"{clean(name)} config incompatible")
            floor = FLEET_MINIMUM.get(name)
            parts = re.match(r"(\d+)\.(\d+)\.(\d+)", str(facts.get("version", "")))
            if floor and parts and tuple(map(int, parts.groups())) < floor:
                problems.append(f"{clean(name)} {clean(facts.get('version'))} older than {'.'.join(map(str, floor))}")
        if problems:
            found.append(f"{clean(consumer.get('id', '?'))[:12]} ({', '.join(problems)})")
    return found


def fleet_proof_roots():
    roots = document(fleet_proof_path()).get("roots")
    return [root for root in roots if isinstance(root, dict)] if isinstance(roots, list) else []


def shared_fleet_root_confirmed():
    configured = [Path(root) for root in os.environ.get("AICODING_SHARED_CONFIG_ROOTS", "").split(":") if root]
    for name in FLEET_ROOTS:
        candidate = HOME / name
        try:
            if candidate.is_mount():
                return True
            physical = candidate.resolve(strict=True)
        except OSError:
            continue
        for root in configured:
            try:
                if root.resolve(strict=True) == physical:
                    return True
            except OSError:
                continue
    return False


def retired(reason):
    """Reasons no code produces any more (fleet gate 2026-09-28, config conflicts 2026-10-02)."""
    reason = str(reason or "")
    return reason in ("claude_consumers_incompatible", "shared_registration_consumers_incompatible",
                      "managed_config_conflict") \
        or reason.endswith("_shared_consumers_incompatible")


def tmux_restart_pending(proc_root=None):
    """True when a running tmux process still executes a replaced binary."""
    root = Path(proc_root or os.environ.get("AICODING_STATUS_PROC", "/proc"))
    try:
        entries = list(root.iterdir())
    except OSError:
        return False
    for entry in entries:
        if not entry.name.isdigit():
            continue
        try:
            target = os.readlink(entry / "exe")
        except OSError:
            continue
        if target.endswith(" (deleted)") and os.path.basename(target[: -len(" (deleted)")]).startswith("tmux"):
            return True
    return False


def result_text(record):
    if not isinstance(record, dict) or not record:
        return "no update result recorded"
    reason = clean(record.get("reason", "reason unknown")).replace("_", " ")
    stamp = record.get("attempted_at")
    target = record.get("target_version")
    target_text = f"; target {clean(target)}" if target else ""
    success = record.get("successful_version")
    success_text = ""
    if success and record.get("state") in ("failed", "blocked", "conflict"):
        success_text = f"; last successful version {clean(success)} at {local_time(record.get('succeeded_at'))}"
    detail = record.get("detail")
    if detail and record.get("state") in ("failed", "blocked", "conflict"):
        reason = f"{reason} ({clean(detail)})"
    return (f"{clean(record.get('state', 'unknown'))} — {reason}; "
            f"{local_time(stamp)} ({freshness(stamp)}; recorded, not rechecked){target_text}{success_text}")


def download_text(download):
    if not isinstance(download, dict):
        return ""
    seconds, restarts = download.get("seconds"), download.get("restarts")
    if not isinstance(seconds, int) or not isinstance(restarts, int) or seconds < 0 or restarts < 0:
        return ""
    took = f"{seconds // 60} min {seconds % 60} s" if seconds >= 60 else f"{seconds} s"
    slow = "; slow: the connection stalled or is slow" if seconds >= SLOW_DOWNLOAD_SECONDS or restarts else ""
    return f"{took}, {restarts} restarted transfers; {local_time(download.get('at'))}{slow}"


def main():
    print("Automatic aicoding updates")
    scheduler()
    records = document(Path(os.environ.get("AICODING_RESULTS_FILE", STATE / "update-results.json"))).get("components", {})
    if not isinstance(records, dict):
        records = {}
    print("\nTools — local installation evidence; update results are saved observations")
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        versions = list(pool.map(installed, TOOLS))
    absent = []
    for tool, version in zip(TOOLS, versions):
        if version == "not detected locally" and not records.get(tool[0]):
            absent.append(tool[1])
            continue
        print(f"  {tool[1]}: {version}")
        print(f"    Last update: {result_text(records.get(tool[0]))}")
    if absent:
        print(f"  Not detected locally: {', '.join(absent)}")
    playwright = DATA / "current/mcp-playwright"
    browser = None
    try:
        if playwright.is_symlink() and playwright.exists():
            cache = DATA / "browser-cache/mcp-playwright" / playwright.resolve().name
            candidate = Path(read(cache / ".browser-bin"))
            if candidate.is_absolute() and within(candidate.resolve(), cache.resolve()) and candidate.is_file() and os.access(candidate, os.X_OK):
                browser = candidate
    except (OSError, RuntimeError):
        pass
    version = command([str(browser), "--version"]) if browser else ""
    print(f"  Playwright Chromium: {clean(version) if version else 'version unavailable' if browser else 'not detected in active managed browser cache'}")
    print(f"    Last browser update: {result_text(records.get('playwright-chromium'))}")
    browser_record = records.get("playwright-chromium")
    download = download_text(browser_record.get("download") if isinstance(browser_record, dict) else None)
    if download:
        print(f"    Last browser download: {download}")
    fleet = fleet_proof_text()
    if fleet is not None:
        print("\nFleet proof (shared config on this host)")
        print(f"  {fleet}")
    print("\nManaged configuration, hooks and skills")
    managed_keys = {"config", "provision"} | {key for key in records if key.startswith(("config-", "mcp-registration-", "hooks", "skills"))}
    if "provision-system" in records:
        managed_keys.add("provision-system")
    for key in sorted(managed_keys):
        print(f"  {clean(key)}: {result_text(records.get(key))}")
    if tmux_restart_pending():
        print("  tmux: updated, active after restart (the running server keeps the previous binary)")
    blockers, notes = split_notes(records, reason_catalog())
    print("\nUnresolved recorded blockers — last observation, not a fresh check")
    if blockers:
        for key, record in sorted(blockers):
            print(f"  {clean(key)}: {result_text(record)}")
    else:
        print("  None recorded. This does not establish that every tool is current.")
    if notes:
        print("\nNotes — nothing to fix unless you want the feature")
        for key, record in notes:
            print(f"  {clean(key)}: {result_text(record)}")
    print("\nTrigger an update: aicoding-auto-update --once")
    print("Scope: supported coding tools and managed blueprint provisioning; not an OS updater.")


UNKNOWN_FIX = "Retry with `aicoding-auto-update --once` and read `~/.local/state/aicoding/auto-update/worker.log`."


def reason_catalog():
    doc = document(Path(__file__).resolve().parent / "status-reasons.json")
    reasons = doc.get("reasons") if isinstance(doc.get("reasons"), dict) else {}
    patterns = doc.get("patterns") if isinstance(doc.get("patterns"), dict) else {}
    return reasons, patterns


def explain(reason, catalog):
    reasons, patterns = catalog
    if isinstance(reasons.get(reason), dict):
        return reasons[reason]
    matches = [p for p in patterns if isinstance(patterns[p], dict) and fnmatch.fnmatchcase(reason, p)]
    if not matches:
        return None
    return patterns[max(matches, key=lambda p: len(p.replace("*", "")))]


def superseded(key, record, records):
    """A tool-verification wait ends once that tool's own update succeeds later."""
    if not key.startswith("provision-") or not str(record.get("reason", "")).endswith("_update_not_verified"):
        return False
    tool = records.get(key[len("provision-"):])
    if not isinstance(tool, dict) or tool.get("state") not in ("current", "updated"):
        return False
    done, seen = epoch(tool.get("succeeded_at")), epoch(record.get("attempted_at"))
    return done is not None and seen is not None and done >= seen


def unresolved(records):
    return sorted((key, rec) for key, rec in records.items()
                  if isinstance(rec, dict) and rec.get("state") in ("blocked", "conflict", "failed")
                  and not superseded(key, rec, records) and not retired(rec.get("reason")))


def split_notes(records, catalog):
    """Unresolved records as (blockers, notes); a note's reason is catalogued kind "info"."""
    blockers, notes = [], []
    for key, rec in unresolved(records):
        entry = explain(clean(rec.get("reason", "")), catalog)
        (notes if entry is not None and entry.get("kind") == "info" else blockers).append((key, rec))
    return blockers, notes


def provision_actionable():
    """Exit 0 when an unresolved blocker is actionable here (kind action, or uncatalogued)."""
    records = document(Path(os.environ.get("AICODING_RESULTS_FILE", STATE / "update-results.json"))).get("components", {})
    catalog = reason_catalog()
    for _key, rec in unresolved(records if isinstance(records, dict) else {}):
        entry = explain(effective_reason(rec), catalog)
        if entry is None or entry.get("kind") == "action":
            return 0
    return 1


def effective_reason(rec):
    """The MCP staging reason wraps "<component>: <state> <reason>"; judge the inner reason."""
    reason = clean(rec.get("reason", "")) or "unknown"
    if reason != "mcp_exact_version_staging_unavailable":
        return reason
    words = clean(rec.get("detail", "")).partition(": ")[2].split()
    if len(words) == 2 and words[0] in ("blocked", "conflict", "failed"):
        return words[1]
    return reason


def fleet_groups():
    """Return [(roots, groups)] for incomplete roots; groups maps missing tools to container ids."""
    merged = []
    for root in fleet_proof_roots():
        if root.get("inventory_complete") is True:
            continue
        groups = {}
        consumers = root.get("consumers") if isinstance(root.get("consumers"), list) else []
        for consumer in consumers:
            if not isinstance(consumer, dict):
                continue
            components = consumer.get("components") if isinstance(consumer.get("components"), dict) else {}
            missing = tuple(c for c in FLEET_CAPABILITIES if c not in components)
            groups.setdefault(missing, []).append(clean(consumer.get("id", "?"))[:12])
        name = clean(root.get("shared_root", "?"))
        for entry in merged:
            if entry[1] == groups:
                entry[0].append(name)
                break
        else:
            merged.append(([name], groups))
    return merged


def doctor():
    print("aicoding doctor: recorded blockers explained (last observations, not fresh checks)")
    problems = 0
    me = self_container_id()[:12]
    records = document(Path(os.environ.get("AICODING_RESULTS_FILE", STATE / "update-results.json"))).get("components", {})
    if not isinstance(records, dict):
        records = {}
    catalog = reason_catalog()
    blockers, notes = split_notes(records, catalog)
    fleet_expected = bool(fleet_proof_roots()) or shared_fleet_root_confirmed()
    fleet = fleet_proof_text(force=True) if fleet_expected else None
    if fleet is not None and not fleet.startswith("valid"):
        print(f"\nFleet proof (warning only): {fleet}")
        print("  Shared config updates do not wait for this. A lagging container may read newer")
        print("  config until its own updater catches up (at most one six-hour pass, or on start).")
        for roots, groups in fleet_groups():
            total = sum(len(ids) for ids in groups.values())
            print(f"  {', '.join(roots)}: {len(groups.get((), []))} of {total} containers pass")
            for missing, ids in sorted(groups.items(), key=lambda g: (-len(g[0]), g[0])):
                if not missing:
                    continue
                label = "probed nothing" if len(missing) == len(FLEET_CAPABILITIES) else f"missing {', '.join(missing)}"
                names = ", ".join(f"{i} (this container)" if me and i == me else i for i in sorted(ids))
                print(f"    {len(ids)} {label}: {names}")
        print("  Tidy up: on the host, stop containers you no longer use.")
    print("\nBlockers")
    if not blockers:
        print("  No recorded blockers. This does not establish that every tool is current.")
    for key, rec in blockers:
        problems += 1
        explain_record(key, rec, catalog)
    if notes:
        print("\nNotes (nothing to fix unless you want the feature)")
        for key, rec in notes:
            explain_record(key, rec, catalog)
    return 1 if problems else 0


def explain_record(key, rec, catalog):
    reason = clean(rec.get("reason", "")) or "unknown"
    entry = explain(reason, catalog)
    print(f"  {clean(key)}: {clean(rec.get('state'))} ({reason}), {local_time(rec.get('attempted_at'))}")
    if rec.get("detail"):
        print(f"    Detail: {clean(rec.get('detail'))}")
    if entry is None:
        print("    Why: this reason is not in the doctor catalog yet (lib/status-reasons.json).")
        print(f"    Fix: {UNKNOWN_FIX}")
    else:
        print(f"    Why: {clean(entry.get('meaning', ''))}")
        print(f"    Fix: {clean(entry.get('fix', UNKNOWN_FIX))}")


if __name__ == "__main__":
    if sys.argv[1:] == ["--provision-actionable"]:
        sys.exit(provision_actionable())
    sys.exit(doctor() if sys.argv[1:] == ["--doctor"] else main())
