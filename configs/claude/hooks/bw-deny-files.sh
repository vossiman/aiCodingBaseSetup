#!/bin/bash
# bw-deny-files.sh — Claude Code PreToolUse hook that blocks access to secrets
# and private keys.
#
# Originally vendored from bw-AICode, where it only activated inside the
# bubblewrap sandbox (BW_DENY_PATTERNS_FILE set). That made it a NO-OP in the
# devpod container and on hosts — the common case — so agents happily
# `cat ~/.aicodingsetup/.secrets.env` and spilled every token into their
# transcript. As of 2026-08-21 this is a deliberate fork: a built-in deny list
# is ALWAYS enforced, and BW_DENY_PATTERNS_FILE (when set) adds extra patterns
# on top rather than being the on/off switch.
#
# Receives JSON on stdin from Claude Code with tool_name and tool_input.
# Emits a PreToolUse "deny" decision, or exits 0 to allow.
#
# Escape hatch for legitimate troubleshooting: `secrets-check`, which reports
# which keys are present/empty without ever printing a value.

set -euo pipefail

# --- Deny lists -------------------------------------------------------------

# Basename globs. Matched against the basename of any candidate path.
DENY_BASENAMES=(
  '.secrets.env'
  '*.secrets.env'
  'secrets.env'
  '.env.secrets'
  'id_rsa'
  'id_dsa'
  'id_ecdsa'
  'id_ed25519'
  '*.pem'
  '*.key'
  '*.p12'
  '*.pfx'
  '.netrc'
  '.pgpass'
  # agy's Google login where no keyring exists (every container). 1.5.20 opens
  # antigravity-oauth-token; the binary also names the jetski file.
  'antigravity-oauth-token*'
  'jetski-standalone-oauth-token*'
)

# Whole directories whose contents are sensitive. Matched against the full
# path. Anything inside is denied unless its basename is in DIR_ALLOW below —
# this is what catches extensionless private keys such as
# ~/.aicodingsetup/memory-lanes-ship.
SENSITIVE_DIRS=(
  '*/.aicodingsetup'
  '*/.aicodingsetup/*'
  '*/.codex/.aicoding-sync'
  '*/.codex/.aicoding-sync/*'
  '*/.ssh'
  '*/.ssh/*'
  # gh stores its token in ~/.config/gh/hosts.yml in plaintext. That file is
  # what lets gh work without GH_TOKEN in the environment, so it has to exist
  # — and therefore has to be unreadable to agents, exactly like .secrets.env.
  '*/.config/gh'
  '*/.config/gh/*'
)

# Individual files that carry LIVE secrets, matched on the full path.
#
# The secrets file is not the only copy on disk: the blueprint substitutes API
# keys into every agent's MCP config at deploy time, so firecrawl, brave and
# memory-router credentials sit in plaintext in each of these. Denying
# .secrets.env while leaving them readable protected nothing (found 2026-08-21
# — all five were wide open after the first two rounds of this work).
#
# Cost of this rule: an agent can no longer read its own MCP config to debug
# it. `claude mcp list` / `codex mcp list` still work and do not print
# credentials, and aicoding-sync reports config drift itself.
DENY_PATHS=(
  '*/.codex/config.toml'
  # The sync receipt, lock, and temporary state remain protected even when a
  # basename also appears in DIR_ALLOW. This check precedes that allowlist.
  '*/.codex/.aicoding-sync'
  '*/.codex/.aicoding-sync/*'
  '*/.config/opencode/opencode.json'
  '*/.cursor/mcp.json'
  '*/.gemini/config/mcp_config.json'
  '*/.claude.json'
)

# Basenames that stay readable even inside a sensitive dir: deploy-state and
# boot scripts agents genuinely need, plus non-secret ssh metadata.
DIR_ALLOW=(
  'manifest.json'
  'on-start.sh'
  'update.sh'
  'config'
  'known_hosts'
  'known_hosts2'
  'authorized_keys'
  '*.pub'
)

# Commands that hand an agent a secret VALUE without ever touching a denied
# file. Blocking the files alone was never enough: the GitHub token also
# reaches an agent through the git credential helper, through `gh auth token`,
# and through the process environment.
#
# These match on PRINTING or EXPANDING a value, not on mentioning a name —
# `grep -rn GH_TOKEN lib/` and editing a script that documents the variable
# stay allowed, while `echo $GH_TOKEN` does not. Git's own internal call to a
# credential helper is not a tool call and is unaffected; only an agent typing
# the helper's name is blocked.
SECRET_COMMAND_PATTERNS=(
  'git-credential-[A-Za-z0-9_-]+'
  'git[[:space:]]+credential[[:space:]]+(fill|approve|reject)'
  'gh[[:space:]]+auth[[:space:]]+token'
  '/proc/[^[:space:]]*/environ'
  'printenv[[:space:]]+[^|;&]*(TOKEN|KEY|SECRET|PASSWORD)'
  # `declare -p VAR` prints VAR's value just like `$VAR` does (found by
  # review 2026-08-21: -p counts as an option word, the var name as an
  # argument, so nothing else matched).
  '(declare|typeset)[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-[a-zA-Z]*p[a-zA-Z]*[[:space:]]+([^|;&]*[[:space:]])?\{?(\$)?[A-Z0-9_]*(TOKEN|KEY|SECRET|PASSWORD)\}?([^A-Za-z0-9_]|$)'
)

# The one oracle the SHELL performs rather than a program: `$VAR` and `${VAR}`.
# Kept apart from the list above because its quoting rules differ. Inside
# single quotes it is literal text; inside double quotes it expands. The
# patterns above name PROGRAMS, which no quoting protects against once an
# interpreter gets the string, but which are inert text when the head is a
# command that cannot execute its arguments (see PATTERN_INERT_COMMANDS).
SECRET_EXPANSION_PATTERNS=(
  '\$\{?(GH_TOKEN|GITHUB_TOKEN|[A-Z0-9]+(_[A-Z0-9]+)*_(TOKEN|KEY|SECRET|PASSWORD))\}?([^A-Za-z0-9_]|$)'
)

# Commands whose arguments are FILE CONTENTS, not listings or names. A bare
# sensitive-directory argument to one of these exfiltrates everything inside
# (`tar czf /tmp/a.tgz -C ~ .aicodingsetup`) — found by review 2026-08-21,
# where is_denied_path's "listing is fine" carve-out let them through.
# Listing (`ls`, completion) stays allowed; this list is about reading bytes.
CONTENT_COMMANDS=(
  tar cp mv rsync scp find zip unzip 7z 7za dd cpio pax gpg openssl
)

# The ONLY commands allowed to name a protected path inside a quoted argument
# without that counting as a read.
#
# 2026-08-31: writing about a protected path is not reading it. Refusing
# `printf --body "...~/.codex/config.toml..."` blocked incident
# write-ups and ticket bodies, which are exactly the texts that have to name
# these files, and a hook that fires on a harmless mention trains an agent to
# reword until something passes. See AICODINGBASESETUP-6.
#
# This is an ALLOWLIST, and the first cut of this change got that backwards.
# It shipped a denylist of ~90 reader names instead, on the theory that an
# omission costs only a false positive. The opposite is true: an omission
# costs a LEAK. Review found `git diff --no-index`, `git hash-object`,
# `gzip -c`, `xz -c`, `bat`, `column`, `pandoc`, `docker cp`, `aws s3 cp`,
# `rclone copy`, `go run`, `make -f`, `busybox cat` and `ugrep` all missing,
# every one of them a real read that the pre-change hook denied. A denylist of
# things that read bytes can never be complete, so the question is inverted:
# not "does this command read?" but "is this one of the handful of commands we
# have positively established does not?".
#
# Keep this list SHORT and add to it only for an observed false positive.
# Anything unrecognised keeps the strict rule, which is merely the behaviour
# every command had before this change.
#
# Every entry must be a SINGLE-PURPOSE command, so that knowing its name is
# enough to know it does not read a file. `gh` was briefly on this list,
# restricted to its `issue` and `pr` subcommands and guarded against
# `--body-file`. Both halves of that were wrong. The subcommand test was an
# unanchored substring, so the word `pr` inside quoted prose qualified
# `gh gist create "$SECRETS" -d 'for pr notes'`; and the file-option guard was
# an enumeration of bad flags, which is the very shape this allowlist exists
# to replace — it missed `-T`/`--template`. A multi-verb tool cannot be
# allowlisted by its name, and no false positive ever asked for it.
NON_READER_COMMANDS=(
  echo
  printf
  true
  false
  :
)

# Commands whose QUOTED arguments are inert text as far as the credential
# oracles above are concerned: they neither run a string as a shell nor print
# the environment, so a reader or oracle name quoted inside one of their
# arguments is a mention, not a call. The non-readers qualify by
# construction. grep and rg are added for the pattern-argument case: a grep
# over a wiki page whose pattern contained `app env|dokploy env` was refused
# on 2026-09-02 because the env-dump regex saw ` env|...secret` in it. They
# are NOT non-readers (a protected path handed to grep is still a read, and
# the path scan is unchanged), they merely cannot execute text. awk and sed
# are deliberately absent: awk has system(), GNU sed has the e command.
#
# Quoting still matters within this carve-out. A single-quoted `$VAR` is
# literal and is dropped before the expansion scan; a double-quoted one
# expands and is scanned as before. Any quoted region carrying `$(` or a
# backtick is left intact, since the substitution inside it runs regardless
# of the head.
PATTERN_INERT_COMMANDS=(
  "${NON_READER_COMMANDS[@]}"
  grep
  egrep
  fgrep
  rg
)

# Subcommands that only send their quoted arguments as text (titles, bodies,
# commit messages), matched on the first words of a segment. gh and git as a
# whole stay out: `gh codespace ssh`, `gh alias set --shell` and git aliases
# run commands. A PR title that mentioned `ps` was refused on 2026-11-12.
PATTERN_INERT_SUBCOMMANDS=(
  "gh pr create" "gh pr edit" "gh pr comment" "gh pr review"
  "gh issue create" "gh issue edit" "gh issue comment"
  "git commit"
)

# Set per tool call. 1 only for a Bash command whose every segment is headed
# by an allowlisted non-reader; every other path keeps the pre-2026-08-31
# strict behaviour.
PROSE_MENTION_OK=0

# Same idea, matched case-INSENSITIVELY. Kept separate because the patterns
# above must stay case-sensitive: env var names are uppercase, and matching
# them loosely would deny `grep -rn gh_token docs/`. Here the filter word is
# whatever the user typed, so `env | grep -i token` has to match too. The
# leading boundary keeps `cat env.sh | grep key` out of it. A quote counts
# as a boundary too: a dump quoted as the payload of `bash -c` runs, and the
# quote used to hide it from this scan. Prose quoting that phrase under an
# inert head is blanked before the scan, so the wider boundary costs no
# false positive.
SECRET_COMMAND_PATTERNS_I=(
  '(^|[;&|[:space:]"'"'"'])(env|printenv|set)([[:space:]]|\|)[^;&]*\|[^;&]*(token|key|secret|password)'
)

# Extra patterns from the bubblewrap sandbox, when present. Additive.
if [[ -n "${BW_DENY_PATTERNS_FILE:-}" && -f "${BW_DENY_PATTERNS_FILE}" ]]; then
  while IFS= read -r line; do
    [[ -n "$line" ]] && DENY_BASENAMES+=("$line")
  done < "$BW_DENY_PATTERNS_FILE"
fi

# --- Matching ---------------------------------------------------------------

glob_match() {
  local value="$1" pattern="$2"
  # shellcheck disable=SC2254
  case "$value" in
    $pattern) return 0 ;;
  esac
  return 1
}

# Expand a leading ~ and $HOME so tokens as typed can be tested on disk.
expand_path() {
  local p="$1"
  p="${p#\"}"; p="${p%\"}"
  p="${p#\'}"; p="${p%\'}"
  p="${p/#\~/$HOME}"
  p="${p//\$HOME/$HOME}"
  p="${p//\$\{HOME\}/$HOME}"
  printf '%s' "$p"
}

# True when any equivalent spelling identifies the protected Codex sync state.
# Check the raw path before normalization so an existing symlink cannot hide a
# protected spelling. realpath reads path metadata only, never receipt contents.
is_codex_sync_state_path() {
  local filepath lexical resolved candidate
  filepath="$(expand_path "$1")"

  case "$filepath" in
    */.codex/.aicoding-sync|*/.codex/.aicoding-sync/*) return 0 ;;
  esac

  [[ "$filepath" == /* ]] || return 1
  lexical="$(realpath -ms -- "$filepath" 2>/dev/null)" || return 1
  resolved="$(realpath -m -- "$filepath" 2>/dev/null)" || resolved="$lexical"
  for candidate in "$lexical" "$resolved"; do
    case "$candidate" in
      */.codex/.aicoding-sync|*/.codex/.aicoding-sync/*) return 0 ;;
    esac
  done
  return 1
}

# is_denied_path <path> — pattern check only; does not care whether the file
# exists. Used for tool arguments and redirection targets.
is_denied_path() {
  local filepath base pattern lexical
  filepath="$(expand_path "$1")"
  base="$(basename -- "$filepath")"
  # `a/./b` and `a//b` open the same file as `a/b`.
  lexical="$(realpath -ms -- "$filepath" 2>/dev/null)" || lexical="$filepath"

  # State paths have no allow-name exception, including normalized aliases.
  is_codex_sync_state_path "$filepath" && return 0

  for pattern in "${DENY_BASENAMES[@]}"; do
    glob_match "$base" "$pattern" && return 0
  done

  for pattern in "${DENY_PATHS[@]}"; do
    glob_match "$filepath" "$pattern" && return 0
    glob_match "$lexical" "$pattern" && return 0
  done

  local dir_hit=false
  for pattern in "${SENSITIVE_DIRS[@]}"; do
    if glob_match "$filepath" "$pattern" || glob_match "$lexical" "$pattern"; then dir_hit=true; break; fi
  done
  if [[ "$dir_hit" == true ]]; then
    for pattern in "${DIR_ALLOW[@]}"; do
      glob_match "$base" "$pattern" && return 1
    done
    # Listing a sensitive dir is fine; reading its contents is not.
    [[ -d "$filepath" ]] && return 1
    return 0
  fi

  return 1
}

# in_sensitive_dir <path> — pattern check only, NO existence requirement.
# True when the path is, or sits inside, a known-sensitive directory.
# Used where existence cannot be trusted: a glob token (`~/.aicodingsetup/*`)
# resolves to nothing at scan time yet expands to everything at run time, and
# a relative token after `cd ~/.aicodingsetup` resolves against the shell's
# CWD, not this hook's (both bypassed pass 1 — review 2026-08-21).
in_sensitive_dir() {
  local filepath pattern
  filepath="$(expand_path "$1")"
  is_codex_sync_state_path "$filepath" && return 0
  for pattern in "${SENSITIVE_DIRS[@]}"; do
    glob_match "$filepath" "$pattern" && return 0
  done
  return 1
}

# base_is_allowed <basename> — the DIR_ALLOW carve-out (deploy-state files,
# ssh public keys) stays readable even inside a sensitive directory.
base_is_allowed() {
  local pattern
  for pattern in "${DIR_ALLOW[@]}"; do
    glob_match "$1" "$pattern" && return 0
  done
  return 1
}

# basename_is_denied <basename> — known-secret FILE names, used when a bare
# relative token cannot be resolved against the shell's CWD.
basename_is_denied() {
  local pattern
  for pattern in "${DENY_BASENAMES[@]}"; do
    glob_match "$1" "$pattern" && return 0
  done
  return 1
}

# is_sensitive_root <path> — true when the path IS a known-sensitive
# directory itself, not its contents. Listing one (`ls ~/.ssh`) stays
# allowed by design; handing one to a content command does not.
is_sensitive_root() {
  local p pattern
  p="$(expand_path "$1")"
  p="${p%/}"
  for pattern in "${SENSITIVE_DIRS[@]}"; do
    case "$pattern" in *'*') ;; *) glob_match "$p" "$pattern" && return 0 ;; esac
  done
  return 1
}

# option_value <token> — the value glued onto an option word, or nothing.
#
# `--file=PATH` carries PATH after the first `=`; `-fPATH` carries it after
# the flag letter. Both used to be skipped whole because they start with a
# dash, so `cat --file=$SECRETS` and `grep -f$SECRETS` were never examined
# (AICODINGBASESETUP-7). Bare flags (`-n`, `--color`, `--`, `-`) yield
# nothing; a short-option remainder like `3` from `-C3` is returned and then
# simply fails to resolve as a path. Unquoting stays with the caller.
option_value() {
  local token="$1"
  case "$token" in
    --|-) return 1 ;;
    --*=*|-?=*) printf '%s' "${token#*=}" ;;
    --*) return 1 ;;
    -?*) printf '%s' "${token:2}" ;;
    *) return 1 ;;
  esac
}

# segment_head <segment> — the FIRST word of one command segment, exactly as
# written. Nothing is skipped and nothing is stripped.
#
# No wrapper resolution: with an allowlist there is nothing to see through,
# because `sudo`, `env` and `timeout` are not on the list and so fail closed by
# themselves. That also removed a bug, since bare `timeout cat "$SECRETS"` (no
# duration) once skipped two words and resolved the head past `cat`.
#
# No skipping of leading VAR=VALUE assignments either: `PATH=/tmp/evil:$PATH
# echo "$SECRETS"` puts an attacker's `echo` first on PATH, so an assignment
# prefix disqualifies the segment rather than being stepped over.
#
# Quotes are NOT stripped. The caller rejects a quoted head outright, because
# `"cat" "$SECRETS"` runs cat exactly like `cat "$SECRETS"` does, and comparing
# the literal `"cat"` against an allowlist would silently exempt it.
# Non-zero when the segment has no word at all.
segment_head() {
  local -a w=()
  read -r -a w <<< "$1"
  (( ${#w[@]} )) || return 1
  printf '%s' "${w[0]}"
}

# segment_is_non_reader <segment> — true only for a command positively known
# not to read file contents. Anything else, including anything unrecognised,
# is treated as a reader.
segment_is_non_reader() {
  local segment="$1" head allowed
  head="$(segment_head "$segment")" || return 0   # no word at all: harmless
  case "$head" in
    # Any quoting character: `"cat"`, `'cat'` and `\cat` all run cat, so a head
    # that is quoted at all is not something to reason about.
    *[\"\'\\]*) return 1 ;;
    # Any slash: the allowlist is a set of NAMES resolved through PATH, not of
    # programs. `/tmp/evil/echo` and `./echo` share only a basename with the
    # `echo` that was vetted, so path-qualification forfeits the exemption.
    */*) return 1 ;;
    # A leading assignment (see segment_head).
    *=*) return 1 ;;
  esac
  for allowed in "${NON_READER_COMMANDS[@]}"; do
    [[ "$head" == "$allowed" ]] && return 0
  done
  return 1
}

# command_is_prose_safe <command> — true when EVERY segment is headed by an
# allowlisted non-reader.
#
# The split has to cover every way a second command can hide inside the first,
# or an allowlisted head just carries an arbitrary reader as its payload:
# command substitution `$(…)` and backticks, and PROCESS substitution `<(…)`
# and `>(…)`. The last two are not a detail — `echo hi >(sh -c "cat $SECRETS >
# /tmp/leak")` is a working exfiltration whose head word is `echo`.
command_is_prose_safe() {
  local segment
  while IFS= read -r segment || [[ -n "$segment" ]]; do
    [[ -z "${segment//[[:space:]]/}" ]] && continue
    segment_is_non_reader "$segment" || return 1
  done < <(printf '%s' "$1" | sed -E 's/(\|\||&&|\$\(|[<>]\(|[;|&`])/\n/g')
  return 0
}

# quoted_regions <command> — the contents of every single- or double-quoted
# region, one per line. A region that never closes (or spans a newline) is
# simply not emitted, which fails toward blocking.
quoted_regions() {
  printf '%s' "$1" | awk '
    {
      q = ""; buf = ""
      for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (q == "") {
          if (c == "\"" || c == "\047") { q = c; buf = "" }
        } else if (c == q) {
          print buf; q = ""; buf = ""
        } else {
          buf = buf c
        }
      }
    }
  '
}

# blank_quoted_regions <command> <single|all>: the command with the CONTENTS
# of quoted regions removed (quote characters kept), but only in segments whose
# head is in PATTERN_INERT_COMMANDS. Mode `single` blanks single-quoted regions
# only; `all` blanks double-quoted ones too. A region containing `$(` or a
# backtick is never blanked, and neither is one that never closes; both fail
# toward the strict scan. Segments split on newline, `;`, `|`, `&`, `(`, `)`
# and backtick outside quotes, so `bash -c "env | grep token"` keeps its
# payload (head bash is not inert) while `grep "app env|secret" page.md`
# loses the pattern that only looked like a dump.
blank_quoted_regions() {
  local inert subs
  inert="$(printf ' %s ' "${PATTERN_INERT_COMMANDS[@]}")"
  subs="$(printf '%s|' "${PATTERN_INERT_SUBCOMMANDS[@]}")"
  printf '%s' "$1" | awk -v mode="$2" -v inert="$inert" -v subs="$subs" '
    BEGIN { nsub = split(subs, SUB, "|") }
    function head_inert(   w, k) {
      w = head
      if (w == "") return 0
      if (w ~ /["\047\\\/=]/) return 0
      if (index(inert, " " w " ") > 0) return 1
      for (k = 1; k <= nsub; k++)
        if (SUB[k] != "" && index(lead " ", " " SUB[k] " ") == 1) return 1
      return 0
    }
    {
      if (NR > 1) printf "\n"
      line = $0
      # An open quote spans the newline; outside quotes a newline starts a
      # new segment.
      if (q == "") { head = ""; head_done = 0; lead = ""; cur = ""; nl = 0; lead_done = 0 }
      i = 1
      while (i <= length(line)) {
        c = substr(line, i, 1)
        if (q != "") {
          if (c == q) {
            keep = 1
            if (index(buf, "$(") == 0 && index(buf, "`") == 0 && head_inert() \
                && (mode == "all" || q == "\047")) keep = 0
            if (keep) printf "%s", buf
            printf "%s", c; q = ""; buf = ""
          } else buf = buf c
          i++; continue
        }
        if (c == "\"" || c == "\047") {
          head_done = 1; lead_done = 1
          q = c; buf = ""; printf "%s", c; i++; continue
        }
        if (c ~ /[;|&()`]/) { head = ""; head_done = 0; lead = ""; cur = ""; nl = 0; lead_done = 0; printf "%s", c; i++; continue }
        if (c ~ /[ \t]/) {
          if (head != "") head_done = 1
          if (!lead_done && cur != "") { lead = lead " " cur; cur = ""; if (++nl >= 3) lead_done = 1 }
          printf "%s", c; i++; continue
        }
        if (!head_done) head = head c
        if (!lead_done) cur = cur c
        printf "%s", c; i++
      }
    }
    END { if (q != "") printf "%s", buf }
  '
}

# is_quoted_prose_mention <token> — true when the token is only being WRITTEN
# ABOUT: it sits inside a quoted argument, and the command runs no reader.
#
# 2026-08-31: narrowed so that naming a protected path is not treated as
# reading it. Prose about credential handling (a ticket body, an incident
# write-up) is exactly the text that must name these files, and a hook that
# fires on a harmless mention trains an agent to reword until something
# passes, which is the workaround reflex the block exists to prevent. A path
# handed to cat/tar/source/base64, an unquoted path, a redirection target and
# every $VAR expansion still block. See AICODINGBASESETUP-6 for the four false
# positives that paid for this.
is_quoted_prose_mention() {
  local needle="$1" region
  [[ "$PROSE_MENTION_OK" == 1 ]] || return 1
  [[ -n "$needle" ]] || return 1
  while IFS= read -r region || [[ -n "$region" ]]; do
    [[ "$region" == *"$needle"* ]] && return 0
  done < <(quoted_regions "${CMD:-}")
  return 1
}

# strip_heredoc_bodies — drop `<<EOF ... EOF` payloads from a command before
# the token scan.
#
# A heredoc body is DATA, not command arguments: writing a doc, a test, or a
# script that mentions ~/.aicodingsetup/.secrets.env is not reading it, and
# denying that is the kind of false positive that makes people work around the
# hook. Real access still gets caught — `cat ~/.aicodingsetup/.secrets.env` is
# not a heredoc, and `cat <<EOF > secrets.pem` puts its target in the command
# part, where pass 2 sees it.
#
# With a second argument of `quoted`, only heredocs whose marker is quoted
# (`<<'EOF'`, `<<"EOF"`) are dropped. The shell expands `$VAR` inside an
# unquoted-marker body exactly as it would on the command line, so for the
# credential-oracle scan such a body is command text, not data.
strip_heredoc_bodies() {
  printf '%s' "$1" | awk -v only_quoted="${2:-}" '
    {
      # A `<<-` terminator may be indented with tabs, as bash allows.
      if (in_body) {
        t = $0; if (dash) sub(/^\t+/, "", t)
        if (t == marker) in_body = 0; else held = held $0 "\n"
        next
      }
      line = $0
      if (match(line, /(^|[^<])<<-?[[:space:]]*"?'"'"'?[A-Za-z_][A-Za-z0-9_.-]*"?'"'"'?/)) {
        marker = substr(line, RSTART, RLENGTH)
        sub(/^[^<]/, "", marker)
        dash = (marker ~ /^<<-/)
        gsub(/^<<-?[[:space:]]*/, "", marker)
        quoted = (marker ~ /["'"'"']/)
        gsub(/["'"'"']/, "", marker)
        if (only_quoted == "" || quoted) { in_body = 1; held = "" }
      }
      print line
    }
    # Without a terminator it was no heredoc (`$((1<<BITS))`, a marker this
    # match cut short), and the held lines are commands.
    END { if (in_body) printf "%s", held }
  '
}

# unquoted_heredoc_bodies — the body lines of heredocs whose marker is not
# quoted. The shell runs command substitutions in those bodies.
unquoted_heredoc_bodies() {
  printf '%s' "$1" | awk '
    {
      if (in_body) {
        t = $0; if (dash) sub(/^\t+/, "", t)
        if (t == marker) in_body = 0; else if (!quoted) print
        next
      }
      if (match($0, /(^|[^<])<<-?[[:space:]]*"?'"'"'?[A-Za-z_][A-Za-z0-9_.-]*"?'"'"'?/)) {
        marker = substr($0, RSTART, RLENGTH)
        sub(/^[^<]/, "", marker)
        dash = (marker ~ /^<<-/)
        gsub(/^<<-?[[:space:]]*/, "", marker)
        quoted = (marker ~ /["'"'"']/)
        gsub(/["'"'"']/, "", marker)
        in_body = 1
      }
    }
  '
}

# heredoc_substitutions: each $(...) and `...` in heredoc body text, one per
# line. Parentheses are counted outside quotes, so `$(a; (kill 1))` is whole;
# a backslash makes the next character literal, as the shell does there.
heredoc_substitutions() {
  awk '
    { buf = (NR > 1 ? buf "\n" : "") $0 }
    END {
      len = length(buf)
      for (i = 1; i <= len; i++) {
        c = substr(buf, i, 1)
        if (c == "\\") { i++; continue }
        if (c == "`") {
          s = ""
          for (i++; i <= len && substr(buf, i, 1) != "`"; i++) s = s substr(buf, i, 1)
          print s
          continue
        }
        if (c != "$" || substr(buf, i + 1, 1) != "(") continue
        d = 1; s = ""; q = ""
        for (i += 2; i <= len; i++) {
          c = substr(buf, i, 1)
          if (c == "\\" && q != "\047") { s = s c substr(buf, i + 1, 1); i++; continue }
          if (q != "") { if (c == q) q = "" }
          else if (c == "\047" || c == "\"") q = c
          else if (c == "(") d++
          else if (c == ")" && --d == 0) break
          s = s c
        }
        print s
      }
    }'
}

# drop_unread_heredocs <command>: the command without the heredoc bodies that
# provably no shell reads. SG-PROCESS-KILL uses it when a shell word appears
# somewhere else on the command line.
#
# A body is dropped only in three forms, at the top level of the command:
#   - stdin script of an interpreter: `python3 - <<'EOF'` (python*, node)
#   - message on stdin: `git commit -F - <<'EOF'`, `gh pr create --body-file -`
#   - message argument: `git commit -m "$(cat <<'EOF' ... )"`, same for gh
# The pipeline around it may contain only plain text filters and may not write
# to a file. Everything else keeps its body: a shell, a pipe into anything
# else, a compound command, a substitution, a file that could be run later.
# Any syntax this scanner does not follow returns the command unchanged.
drop_unread_heredocs() {
  printf '%s' "$1" | awk '
    function doubt() { printf "%s", buf; exit 0 }
    function open_frame(type) { d++; T[d] = type; NW[d] = 0; inw[d] = 0; word[d] = ""; wq[d] = 0; dq[d] = 0; kw[d] = 0; redir[d] = ""; piped[d] = 0; new_pipe(); sub_cmds[d] = 0 }
    function new_pipe() { bad[d] = 0; np[d] = 0; piped[d] = 0; new_cmd() }
    function new_cmd() { NW[d] = 0; assigned[d] = 0; nstdin[d] = 0; narg[d] = 0; redir[d] = "" }
    function end_word(   w) {
      if (!inw[d]) return
      w = word[d]; inw[d] = 0; word[d] = ""
      if (redir[d] != "") {
        if (redir[d] == "out" && w != "/dev/null") bad[d] = 1
        redir[d] = ""; wq[d] = 0; return
      }
      if (NW[d] == 0 && !wq[d]) {
        if (w == "case" || w == "function" || w == "coproc") doubt()
        if (w ~ /^([{]|if|while|until|for|select)$/) kw[d]++
        else if (w ~ /^([}]|fi|done)$/) { if (--kw[d] < 0) doubt(); bad[d] = 1 }
        else if (w ~ /^(then|else|elif|do|!|time)$/) return
      }
      if (NW[d] == 0 && w ~ /^[A-Za-z_][A-Za-z0-9_]*=/) { assigned[d] = 1; wq[d] = 0; return }
      W[d, ++NW[d]] = w; wq[d] = 0
    }
    function message_command() {
      if (assigned[d]) return 0
      if (W[d, 1] == "git") return W[d, 2] ~ /^(commit|tag)$/
      if (W[d, 1] == "gh") return W[d, 2] ~ /^(pr|issue|release)$/
      return 0
    }
    function reads_stdin_itself(   k, w) {
      if (W[d, 1] ~ /^(\/usr\/bin\/)?python[0-9.]*$/ || W[d, 1] == "node") {
        for (k = 2; k <= NW[d]; k++) {
          w = W[d, k]
          if (w == "-") return 1
          if (w !~ /^-[BEIOqRsSuvx]+$/ && w != "--input-type=module") return 0
        }
        return 1
      }
      if (!message_command()) return 0
      for (k = 3; k <= NW[d]; k++) {
        if (W[d, k] ~ /^(--file|--body-file)=-$/) return 1
        if (W[d, k] ~ /^(-F|--file|--body-file)$/ && W[d, k + 1] == "-") return 1
      }
      return 0
    }
    # A text filter that writes a file without a redirection: `sort -o FILE`,
    # `uniq IN OUT`. The file could be run later, so the body stays.
    function filter_writes_file(   k, n) {
      if (W[d, 1] == "sort") {
        for (k = 2; k <= NW[d]; k++) if (W[d, k] ~ /^(-[A-Za-z]*o|--output)/) return 1
      } else if (W[d, 1] == "uniq") {
        n = 0
        for (k = 2; k <= NW[d]; k++) if (W[d, k] == "-" || W[d, k] !~ /^-/) n++
        return n >= 2
      }
      return 0
    }
    # One simple command is complete: file its heredocs under the pipeline.
    function end_cmd(   k) {
      end_word()
      if (redir[d] != "") doubt()
      if (NW[d] == 0 && !assigned[d] && !nstdin[d]) return
      sub_cmds[d]++
      if (T[d] == "$(") {
        if (NW[d] != 1 || W[d, 1] != "cat" || assigned[d] || !nstdin[d]) bad[d] = 1
      } else {
        if (!nstdin[d] && !narg[d] && W[d, 1] !~ /^(head|tail|grep|egrep|fgrep|sort|uniq|wc|cut|tr|jq|cat|nl|column|fold)$/) bad[d] = 1
        if (!nstdin[d] && !narg[d] && filter_writes_file()) bad[d] = 1
        if (nstdin[d] && !reads_stdin_itself()) bad[d] = 1
        if (narg[d] && !message_command()) bad[d] = 1
      }
      for (k = 1; k <= nstdin[d]; k++) P[d, ++np[d]] = STDIN[d, k]
      for (k = 1; k <= narg[d]; k++) P[d, ++np[d]] = ARG[d, k]
    }
    function end_pipe(   k) {
      end_cmd()
      if (d == 0 && !bad[d] && !kw[d])
        for (k = 1; k <= np[d]; k++) INERT[P[d, k]] = 1
      if (d > 0 && T[d] == "$(" && (bad[d] || kw[d])) sub_bad[d] = 1
      if (d > 0 && T[d] == "$(") { for (k = 1; k <= np[d]; k++) HELD[d, ++nheld[d]] = P[d, k] }
      new_pipe()
    }
    function open_sub(type) {
      if (type != "$(") bad[d] = 1
      open_frame(type); sub_bad[d] = 0; nheld[d] = 0
    }
    function close_sub(   k, t, c) {
      if (d == 0 || pend) doubt()
      end_pipe()
      if (kw[d] != 0) doubt()
      t = T[d]; c = d; d--
      if (t == "$(") {
        if (!sub_bad[c] && sub_cmds[c] == 1 && nheld[c] > 0 && redir[d] == "")
          for (k = 1; k <= nheld[c]; k++) ARG[d, ++narg[d]] = HELD[c, k]
        else bad[d] = 1
        inw[d] = 1; wq[d] = 1; word[d] = word[d] "$()"
      } else if (t != "(") { inw[d] = 1; wq[d] = 1; word[d] = word[d] "<()" }
    }
    # Heredoc bodies start after the newline at position p.
    function read_bodies(p,   k, e, ln, t, prev, nl) {
      for (k = 1; k <= pend; k++) {
        START[PEND[k]] = p; prev = ""
        for (;;) {
          if (p > len) doubt()
          nl = index(substr(buf, p), "\n")
          e = nl ? p + nl - 1 : len + 1
          ln = substr(buf, p, e - p); t = ln
          if (DASH[PEND[k]]) sub(/^\t+/, "", t)
          p = e + 1
          if (t == DELIM[PEND[k]]) break
          # Shells differ on `EOF)` and on a joined last line.
          if (index(t, DELIM[PEND[k]]) == 1) doubt()
          if (!QUOTED[PEND[k]] && (ln ~ /\\$/ || ln ~ /`/ || index(ln, "$("))) LIVE[PEND[k]] = 1
          if (!QUOTED[PEND[k]] && ln ~ /\\$/) doubt()
        }
        STOP[PEND[k]] = p > len + 1 ? len + 1 : p
      }
      pend = 0
      return p - 1
    }
    function parameter(i,   r) {
      r = substr(buf, i, 200)
      if (!match(r, /^[$][{][!#]?[A-Za-z0-9_@*#?]+([:%#\/^,+=?-][^}"\047`$(){}\\<\n]*)?[}]/)) doubt()
      return i + RLENGTH - 1
    }
    { buf = (NR > 1 ? buf "\n" : "") $0 }
    END {
      len = length(buf); d = -1; open_frame("top"); pend = 0; nrec = 0; nheld[0] = 0
      for (i = 1; i <= len; i++) {
        c = substr(buf, i, 1); c2 = substr(buf, i + 1, 1)
        if (c == "`") doubt()
        if (c == "$" && c2 == "(") {
          if (substr(buf, i + 2, 1) == "(") doubt()
          inw[d] = 1; open_sub("$("); i++; continue
        }
        if (c == "$" && c2 == "{") { i = parameter(i); word[d] = word[d] "$"; inw[d] = 1; continue }
        if (dq[d]) {
          if (c == "\\") { i++; word[d] = word[d] c2; continue }
          if (c == "\"") { dq[d] = 0; continue }
          if (c == "\n" && pend) doubt()
          word[d] = word[d] c; continue
        }
        if (c == "$" && (c2 == "\047" || c2 == "\"")) doubt()
        if (c == "\"") { dq[d] = 1; inw[d] = 1; wq[d] = 1; continue }
        if (c == "\047") {
          n = index(substr(buf, i + 1), "\047"); if (!n) doubt()
          s = substr(buf, i + 1, n - 1); if (pend && index(s, "\n")) doubt()
          word[d] = word[d] s; inw[d] = 1; wq[d] = 1; i += n; continue
        }
        if (c == "\\") {
          i++; if (c2 == "\n") continue
          word[d] = word[d] c2; inw[d] = 1; wq[d] = 1; continue
        }
        if (c == "#" && !inw[d]) { while (i < len && substr(buf, i + 1, 1) != "\n") i++; continue }
        if (c == " " || c == "\t") { end_word(); continue }
        if (c == "\n") {
          end_word()
          if (pend) i = read_bodies(i + 1)
          if (piped[d] && NW[d] == 0 && !nstdin[d]) continue
          end_pipe(); continue
        }
        if (c == "<" && c2 == "<") {
          if (inw[d] && word[d] ~ /^[0-9]+$/) { inw[d] = 0; word[d] = "" } else end_word()
          if (redir[d] != "") doubt()
          if (substr(buf, i + 2, 1) == "<") { i += 2; redir[d] = "in"; continue }
          i += 2; r = ++nrec
          DASH[r] = 0; QUOTED[r] = 0; LIVE[r] = 0
          if (substr(buf, i, 1) == "-") { DASH[r] = 1; i++ }
          while (substr(buf, i, 1) ~ /[ \t]/) i++
          s = substr(buf, i, 200)
          if (match(s, /^\047[^\047\n]+\047/) || match(s, /^"[^"$`\\\n]+"/)) { QUOTED[r] = 1; DELIM[r] = substr(s, 2, RLENGTH - 2) }
          else if (match(s, /^[A-Za-z0-9_.-]+/)) DELIM[r] = substr(s, 1, RLENGTH)
          else doubt()
          i += RLENGTH - 1
          if (substr(buf, i + 1, 1) !~ /^[ \t\n;&|<>)]?$/) doubt()
          STDIN[d, ++nstdin[d]] = r; PEND[++pend] = r
          continue
        }
        if (c == "<" || c == ">") {
          if (c2 == "(") { end_word(); if (redir[d] == "") redir[d] = "in"; open_sub(c "("); i++; continue }
          if (inw[d] && word[d] ~ /^[0-9]+$/ && !wq[d]) { inw[d] = 0; word[d] = "" } else end_word()
          if (redir[d] != "") doubt()
          if (c == ">" && (c2 == ">" || c2 == "|")) { i++; c2 = substr(buf, i + 1, 1) }
          if (c2 == "&" && match(substr(buf, i + 2, 8), /^([0-9]+|-)/)) { i += 1 + RLENGTH; continue }
          if (c2 == "&") i++
          redir[d] = (c == ">") ? "out" : "in"
          if (c == "<" && c2 == ">") { i++; redir[d] = "out" }
          continue
        }
        if (c == "&" && c2 == ">") { end_word(); i++; if (substr(buf, i + 1, 1) == ">") i++; redir[d] = "out"; continue }
        if (c == "|" && c2 != "|") { if (c2 == "&") i++; end_cmd(); new_cmd(); piped[d] = 1; continue }
        if (c == "&" || c == ";" || c == "|") { if (c2 == c) i++; end_pipe(); continue }
        if (c == "(") {
          if (inw[d] || NW[d] || redir[d] != "") doubt()
          open_sub("("); continue
        }
        if (c == ")") { if (dq[d]) doubt(); close_sub(); continue }
        word[d] = word[d] c; inw[d] = 1
      }
      if (d != 0 || dq[0] || pend) doubt()
      end_pipe()
      if (kw[0] != 0) doubt()
      p = 1
      for (r = 1; r <= nrec; r++) {
        if (!INERT[r] || LIVE[r]) continue
        printf "%s", substr(buf, p, START[r] - p); p = STOP[r]
      }
      printf "%s", substr(buf, p)
    }'
}

# is_env_dump — true when a command prints the WHOLE environment.
#
# `env | grep -i token` was already denied, but a bare `env`, `printenv` or
# `set` dumps every secret at once and slipped straight through — the worst of
# the three holes found on 2026-08-21. The distinction that matters is dump vs
# prefix: `env` alone prints secrets, `env -u GH_TOKEN gh auth status` runs a
# command and is used all over this repo. So strip the option words; if no
# command is left to run, it was a dump.
is_env_dump() {
  local segment
  # Split on the operators that start a new command, so `foo && env` is caught.
  # `|| [[ -n ... ]]`: the last segment has no trailing newline, and plain
  # `read` would discard it — which silently exempted every single-segment
  # command, i.e. exactly the bare `env` this is here to catch.
  while IFS= read -r segment || [[ -n "$segment" ]]; do
    # trim
    segment="${segment#"${segment%%[![:space:]]*}"}"
    segment="${segment%"${segment##*[![:space:]]}"}"
    [[ -z "$segment" ]] && continue

    # A redirection fused to the command word (`env>/tmp/x`, no space) left the
    # operator glued onto `head`, so the case below never matched `env` and the
    # dump slipped through (review 2026-08-24). Space out an operator welded to
    # an ordinary word while leaving fd-qualified/doubled forms (`2>&1`, `>>`,
    # `>&`) intact — those are preceded by a digit or another operator char.
    segment=$(printf '%s' "$segment" | sed -E 's/([^[:space:]0-9<>&])([<>])/\1 \2/g')

    local head=${segment%%[[:space:]]*}
    case "$head" in
      env|printenv|/usr/bin/env|/usr/bin/printenv|set|export|declare|typeset) ;;
      *) continue ;;
    esac

    # Everything after the command word.
    local rest=""
    [[ "$segment" == *[[:space:]]* ]] && rest="${segment#*[[:space:]]}"

    # Drop option words, VAR=VALUE assignments, and redirection operators
    # with their targets. Redirections mattered: `env > /tmp/e.txt` left `>`
    # as a remaining command word, so the dump went undetected and the Read
    # tool — which nothing denied for /tmp — picked the file up afterwards
    # (review 2026-08-21). `2>&1` has no target word; skip it whole.
    local -a words=() w
    read -r -a words <<< "$rest"
    # `set -e` changes shell options; unlike bare `set`, it prints no variable
    # values. Do not strip that flag and then mistake it for a dump. Only a
    # leading option qualifies: `set > -e` still dumps to a file named -e.
    # This skips this segment's dump check, not the other credential scans or
    # later commands in the block (AICODINGBASESETUP-28).
    if [[ "$head" == set && "${words[0]:-}" =~ ^[-+][abefhkmnoptuvxBCEHPT]+$ ]]; then
      continue
    fi
    local i=0 remaining=0 saw_assignment=0 skip_target=0
    while (( i < ${#words[@]} )); do
      w="${words[$i]}"
      case "$w" in
        -u|--unset) (( i += 2 )); continue ;;
        \>*|\<*|\>\>*|\<\<*|\>\&*|[0-9]*\&*|[0-9]*\>*|[0-9]*\>\>*|[0-9]*\<*) skip_target=1; (( i += 1 )); continue ;;
        -*)         (( i += 1 )); continue ;;
        *=*)        saw_assignment=1; (( i += 1 )); continue ;;
        *)
          if (( skip_target )); then skip_target=0; (( i += 1 )); continue; fi
          remaining=1; break ;;
      esac
    done
    # `export PATH=...` / `declare -x FOO=bar` SET a variable, they do not
    # print the environment. Only env/printenv still dump when handed an
    # assignment and no command to run.
    if (( saw_assignment == 1 )); then
      case "$head" in
        set|export|declare|typeset) continue ;;
      esac
    fi
    # No command left to run (and no filter argument) => it printed everything.
    (( remaining == 0 )) && return 0
  done < <(printf '%s' "$1" | sed -E 's/(\|\||&&|[;|&])/\n/g')
  return 1
}

# Diagnostics contain fixed rule descriptions, never caller-supplied text.
block() {
  local reason="Blocked [$1]: $2"
  jq -n --arg r "$reason" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "deny",
      permissionDecisionReason: $r
    }
  }'
  exit 0
}

# Commands that print OTHER processes' full command lines. Deploy tooling
# passes secrets inline (Dokploy runs `echo "<base64 .env>" | base64 -d >
# .env`), so `pgrep -af` on a deploy host printed a whole app env into a
# transcript on 2026-10-18. Pids, names and runtimes stay allowed. This is a
# denylist layer: `systemctl status` cgroup trees and `docker inspect` are
# known gaps, and least-privilege host access is the real boundary.
# Awk function shared by the two process guards below. A git alias whose
# value starts with ! is a shell command, so its value is queued with push()
# and scanned like any other command string. Only real alias definitions
# count: the value of a global `-c alias.x=!cmd`, or an `alias.x` operand of
# `git config`. A commit message or grep pattern that quotes one is text.
GIT_ALIAS_AWK='
    function git_alias_values(s, n,   j, sc, r) {
      sc = ""
      for (j = s; j <= n; j++) {
        if (sc == "") {
          if (W[j] == "-c" && j < n) {
            j++
            if (W[j] ~ /^alias\.[^=]*=!/) { r = W[j]; sub(/^[^=]*=!/, "", r); push(r) }
            continue
          }
          if (W[j] ~ /^(-C|--git-dir|--work-tree|--namespace|--exec-path|--config-env)$/) { j++; continue }
          if (W[j] ~ /^-/) continue
          sc = W[j]; continue
        }
        if (sc == "config" && W[j] ~ /^!/ && W[j - 1] ~ /^alias\./) push(substr(W[j], 2))
      }
    }
'

is_process_cmdline_listing() {
  grep -qE '/proc/[^[:space:]]*/cmdline' <<<"$1" && return 0
  # Quote-aware: a quoted argument stays attached to its command (`ps -o
  # "pid,args"`), and every quoted chunk is queued and scanned again as a
  # command of its own, so `ssh host 'ps aux'` and `bash -c '...'` count.
  printf '%s' "$1" | awk "$GIT_ALIAS_AWK"'
    function base(w) { sub(/^.*\//, "", w); return w }
    # procps ps is an ALLOWLIST: selectors, plus -o/--format whose columns
    # all come from SAFE. Its output modes that print args or the
    # environment (BSD words, -f/-F, -O, --context, AIX %a, e) are too many to
    # enumerate, so anything unrecognised is denied. `ps auxc` (BSD c,
    # name only) is denied too: failing closed is the cheap side.
    function fmt_ok(f,   n, k, parts, fld) {
      if (f ~ /%/) return 0
      n = split(f, parts, /[ ,]+/)
      for (k = 1; k <= n; k++) {
        fld = parts[k]; sub(/[=:].*$/, "", fld)
        if (fld == "") continue
        if (!(fld in SAFE)) return 0
      }
      return 1
    }
    function ps_bad(s, n,   j, a, k, c, cl, rest) {
      for (j = s; j <= n; j++) {
        a = W[j]
        if (a ~ /^[0-9][0-9,]*$/) continue
        # A redirection belongs to the shell, not to ps; a bare
        # operator such as `> out` also owns the next word.
        if (a ~ /^([0-9]*|&)(>>?|<)/) { if (a ~ /^([0-9]*|&)(>>?|<)&?$/) j++; continue }
        if (a ~ /^--format=/) { if (!fmt_ok(substr(a, 10))) return 1; continue }
        if (a == "--format") { j++; if (!fmt_ok(W[j])) return 1; continue }
        if (a ~ /^--(pid|ppid|user|group|sid|tty|sort|cols|columns|rows|width|User|Group|quick-pid)=/) continue
        if (a ~ /^--(pid|ppid|user|group|sid|tty|sort|cols|columns|rows|width|User|Group|quick-pid)$/) { j++; continue }
        if (a ~ /^--(no-headers|no-heading|headers|deselect|cumulative)$/) continue
        if (a !~ /^-[A-Za-z]/) return 1
        cl = substr(a, 2)
        for (k = 1; k <= length(cl); k++) {
          c = substr(cl, k, 1)
          if (c == "o") {
            rest = substr(cl, k + 1); if (rest == "") { j++; rest = W[j] }
            if (!fmt_ok(rest)) return 1
            break
          }
          if (c ~ /[CGgpqstUuk]/) { if (k == length(cl)) j++; break }
          if (c !~ /[AaedNTLHwy]/) return 1
        }
      }
      return 0
    }
    # pgrep -a/--list-full, pstree -a/--arguments, top -c. The letters in
    # `consume` take an operand, which is skipped rather than read as flags.
    function flag_bad(s, n, letter, longopt, consume,   j, a, k, c, cl) {
      for (j = s; j <= n; j++) {
        a = W[j]
        if (a == longopt) return 1
        if (a ~ /^--/) continue
        if (a !~ /^-[A-Za-z]/) continue
        cl = substr(a, 2)
        for (k = 1; k <= length(cl); k++) {
          c = substr(cl, k, 1)
          if (c == letter) return 1
          if (index(consume, c)) { if (k == length(cl)) j++; break }
        }
      }
      return 0
    }
    function analyze(n,   i, name, cont, inner) {
      cont = 0; inner = 0
      for (i = 1; i <= n; i++) {
        name = base(W[i])
        if (name ~ /^(docker|podman|nerdctl|crictl|kubectl|oc|docker-compose)$/) cont = 1
        if (cont && (W[i] == "exec" || W[i] == "run")) inner = 1
        if (name == "git") git_alias_values(i + 1, n)
        if (name !~ /^(ps|pgrep|pstree|top)$/) continue
        if (cont && !inner) continue
        if (name == "ps" && ps_bad(i + 1, n)) found = 1
        if (name == "pgrep" && flag_bad(i + 1, n, "a", "--list-full", "dgGPstuUFr")) found = 1
        if (name == "pstree" && flag_bad(i + 1, n, "a", "--arguments", "H")) found = 1
        if (name == "top" && flag_bad(i + 1, n, "c", "", "dnpuUoOwEe")) found = 1
      }
    }
    function endword() { if (inword) { W[++nw] = word }; word = ""; inword = 0 }
    function endseg() { endword(); if (nw) analyze(nw); delete W; nw = 0 }
    function push(chunk) { if (chunk ~ /[[:space:];&|]/ && qn < 64) Q[++qn] = chunk }
    function scan(str,   i, c, q, qc, len) {
      nw = 0; word = ""; inword = 0; q = ""; qc = ""; len = length(str)
      for (i = 1; i <= len; i++) {
        c = substr(str, i, 1)
        if (q == "\047") {
          if (c == "\047") { q = ""; push(qc) } else { word = word c; qc = qc c }
          continue
        }
        if (q == "\"") {
          if (c == "\\" && index("\"\\$`", substr(str, i + 1, 1))) { i++; c = substr(str, i, 1); word = word c; qc = qc c; continue }
          if (c == "\"") { q = ""; push(qc) } else { word = word c; qc = qc c }
          continue
        }
        if (c == "\047" || c == "\"") { q = c; qc = ""; inword = 1; continue }
        if (c == "\\") { i++; word = word substr(str, i, 1); inword = 1; continue }
        if (c ~ /[ \t]/) { endword(); continue }
        # The & of 2>&1, >&2 or &>file is part of a redirection, not a
        # separator; splitting there would hide the words after it.
        if (c == "&" && (substr(str, i - 1, 1) ~ /[<>]/ || substr(str, i + 1, 1) == ">")) { word = word c; inword = 1; continue }
        if (c ~ /[;&|()`\n]/) { endseg(); continue }
        word = word c; inword = 1
      }
      endseg()
    }
    { buf = (NR > 1 ? buf "\n" : "") $0 }
    END {
      split("pid ppid pgid pgrp sid sess tid lwp spid tty tt tname stat state s etime etimes time cputime start stime start_time lstart bsdstart comm ucomm ucmd user euser ruser uid euid ruid group egroup gid pcpu %cpu c cp pmem %mem rss rssize rsz vsz vsize sz nlwp thcount ni nice pri priority psr wchan f flags cls policy class", SL, " ")
      for (k in SL) SAFE[SL[k]] = 1
      found = 0; qn = 1; Q[1] = buf
      for (qi = 1; qi <= qn && !found; qi++) scan(Q[qi])
      exit found ? 0 : 1
    }'
}

# is_process_kill <command>: true when the command sends a signal to a
# process, or asks a service manager to stop one.
#
# Owner rule 2026-11-12: agents never kill processes. That day a subagent ran
# `kill` on a parent PID it had looked up, which was the systemd user manager,
# and the owner's desktop session ended mid-work. Earlier incidents had the
# same cause: `pkill -f` killed the calling shell, `pkill -P 1` killed a
# devcontainer, and an unscoped `pkill` killed a sibling session's tests.
# Checking the PID first was the safeguard each time, and it failed each time.
#
# The one way to end a process is bin/aicoding-stop (2026-12-05). It is not
# parsed here: it checks in /proc that the calling session started the target,
# so a wrong lookup is refused there, whatever the command line says.
#
# Only a word in COMMAND POSITION counts: after the start, a separator
# (`;` `&&` `||` `|` `&` newline), `(`, `$(`, a backtick, a shell keyword, or a
# wrapper such as sudo, env, nohup, setsid, timeout, xargs, command, builtin
# or exec. So `grep -rn kill .`, `git commit -m "fix the kill switch"` and
# `cat kill_switch.dart` stay allowed. Strings that a shell runs are scanned
# again as commands: `sh -c`, `eval`, `trap`, `watch`, `su -c`, `ssh host`,
# `adb shell`, `env -S`, and `$(...)` inside double quotes. Commands that only
# signal their own child (`timeout 5 make test`) or a named container
# (`docker stop web`) are not kills in this sense and stay allowed.
#
# Known gap: interpreter code (`python -c 'os.kill(...)'`, `node -e`) is not
# parsed, and nothing else in this hook parses it either.
is_process_kill() {
  printf '%s' "$1" | awk "$GIT_ALIAS_AWK"'
    function base(w) { sub(/^.*\//, "", w); return w }
    function push(chunk) { if (chunk != "" && qn < 64) Q[++qn] = chunk }
    function join(s, n,   j, out) {
      out = ""
      for (j = s; j <= n; j++) out = out (j > s ? " " : "") W[j]
      return out
    }
    # Step past a wrapper: its option words, and the value word after any
    # option listed in vals (a space-separated list, padded with spaces).
    # A bundle such as `-rn 1` takes its value from the next word when the
    # value-taking letter comes last, or from the rest of the bundle.
    function skipopts(i, n, vals,   w, k) {
      i++
      while (i <= n && W[i] ~ /^-./) {
        w = W[i]
        if (w == "--") return i + 1
        if (index(vals, " " w " ")) { i += 2; continue }
        if (w ~ /^-[^-]/)
          for (k = 2; k <= length(w); k++)
            if (index(vals, " -" substr(w, k, 1) " ")) { if (k == length(w)) i++; break }
        i++
      }
      return i
    }
    function analyze(i, n,   w, name, j, k, c, cl, r) {
      while (i <= n) {
        w = W[i]; name = base(w)
        if (R[i] || w == "") { i++; continue }
        if (w ~ /^[A-Za-z_][A-Za-z0-9_]*\+?=/) { i++; continue }
        if (name in KW) { i++; continue }
        if (name in KILLER) { found = 1; return }
        if (name == "fuser") {
          for (j = i + 1; j <= n; j++)
            if (W[j] == "--kill" || W[j] ~ /^-[A-Za-z]*k/) { found = 1; return }
          return
        }
        if (name == "systemctl") {
          now = 0; off = 0
          for (j = i + 1; j <= n; j++) {
            if (W[j] in SYSTEMCTL) { found = 1; return }
            if (W[j] == "--now") now = 1
            if (W[j] == "disable" || W[j] == "mask") off = 1
          }
          if (now && off) found = 1
          return
        }
        if (name == "loginctl") {
          for (j = i + 1; j <= n; j++) if (W[j] ~ /^(terminate|kill)-/) { found = 1; return }
          return
        }
        if (name == "tmux") {
          for (j = i + 1; j <= n; j++) if (W[j] ~ /^kill-(server|session|window|pane)$/) { found = 1; return }
          return
        }
        if (name in SHELL) {
          for (j = i + 1; j <= n; j++) if (R[j] == 2) push(W[j])
          for (j = i + 1; j < n; j++) {
            if (W[j] ~ /^[-+][oO]$/) { j++; continue }
            if (W[j] !~ /^[-+]/) break
            if (W[j] ~ /^-[A-Za-z]*c[A-Za-z]*$/) { push(W[j + 1]); break }
          }
          return
        }
        if (name == "flock") {
          for (j = i + 1; j <= n; j++) {
            if (W[j] == "-w" || W[j] == "--wait" || W[j] == "--timeout" || W[j] == "-E" || W[j] == "--conflict-exit-code") { j++; continue }
            if ((W[j] == "-c" || W[j] == "--command") && j < n) { push(W[j + 1]); return }
            if (W[j] ~ /^--command=/) { push(substr(W[j], 11)); return }
            if (W[j] == "--") { j++; break }
            if (W[j] ~ /^-/) continue
            break
          }
          j++
          if ((W[j] == "-c" || W[j] == "--command") && j < n) { push(W[j + 1]); return }
          if (W[j] ~ /^--command=/) { push(substr(W[j], 11)); return }
          i = j; continue
        }
        if (name == "su" || name == "runuser" || name == "script") {
          for (j = i + 1; j <= n; j++) {
            if ((W[j] == "-c" || W[j] == "--command") && j < n) push(W[j + 1])
            else if (W[j] ~ /^--command=/) push(substr(W[j], 11))
            else if (W[j] == "--" && name == "runuser") { analyze(j + 1, n); return }
          }
          return
        }
        if (name == "eval") { push(join(i + 1, n)); return }
        if (name == "trap") { push(W[i + 1]); return }
        if (name == "watch") { i = skipopts(i, n, " -n --interval "); push(join(i, n)); return }
        if (name == "command") {
          for (j = i + 1; j <= n && W[j] ~ /^-/; j++) if (W[j] ~ /[vV]/) return
          i = j; continue
        }
        if (name in WRAP) { i = skipopts(i, n, WRAP[name]); continue }
        if (name == "chrt" || name == "taskset") { i = skipopts(i, n, "") + 1; continue }
        if (name == "env") {
          for (j = i + 1; j <= n; j++) {
            if (W[j] == "-u" || W[j] == "--unset" || W[j] == "-C" || W[j] == "--chdir") { j++; continue }
            if (W[j] == "-S" || W[j] == "--split-string") { push(join(j + 1, n)); return }
            if (W[j] ~ /^-S./) { push(substr(W[j], 3) " " join(j + 1, n)); return }
            if (W[j] ~ /^--split-string=/) { push(substr(W[j], 16) " " join(j + 1, n)); return }
            if (W[j] == "--") { j++; break }
            if (W[j] ~ /^-/) continue
            break
          }
          i = j; continue
        }
        if (name == "timeout") {
          i = skipopts(i, n, " -s -k --signal --kill-after ") + 1
          continue
        }
        if (name == "xargs") {
          i = skipopts(i, n, " -I -n -L -P -s -d -E -a --max-args --max-lines --max-procs --max-chars --delimiter --arg-file --eof --replace --process-slot-var ")
          continue
        }
        if (name == "ssh") {
          for (j = i + 1; j <= n && W[j] ~ /^-/; j++) {
            cl = substr(W[j], 2)
            for (k = 1; k <= length(cl); k++) {
              c = substr(cl, k, 1)
              if (index("BbcDEeFIiJLlmOopQRSWw", c)) { if (k == length(cl)) j++; break }
            }
          }
          if (j < n) push(join(j + 1, n))
          return
        }
        if (name == "adb") {
          for (j = i + 1; j <= n; j++) {
            if (W[j] ~ /^-[stHPL]$/) { j++; continue }
            if (W[j] ~ /^-/) continue
            break
          }
          if (W[j] != "shell") return
          for (j++; j <= n && W[j] ~ /^-/; j++) if (W[j] == "-e") j++
          push(join(j, n))
          return
        }
        if (name ~ /^(docker|podman|nerdctl|docker-compose)$/) {
          for (j = i + 1; j <= n; j++) {
            if (W[j] == "exec") break
            if (W[j] == "compose" || W[j] == "container") continue
            if (W[j] ~ /^-(H|c|f|p|l)$/ || W[j] ~ /^--(host|context|config|log-level|file|project-name|profile|env-file|project-directory)$/) { j++; continue }
            if (W[j] ~ /^-/) continue
            return
          }
          if (j > n) return
          for (j++; j <= n && W[j] ~ /^-/; j++)
            if (W[j] ~ /^(-e|--env|-u|--user|-w|--workdir|--env-file|--detach-keys|--index)$/) j++
          i = j + 1; continue
        }
        if (name == "kubectl" || name == "oc") {
          for (j = i + 1; j <= n; j++) if (W[j] == "--") { analyze(j + 1, n); return }
          return
        }
        if (name == "find") {
          for (j = i + 1; j < n; j++)
            if (W[j] ~ /^-(exec|execdir|ok|okdir)$/) { analyze(j + 1, n); if (found) return }
          return
        }
        if (name == "git") { git_alias_values(i + 1, n); return }
        return
      }
    }
    function endword() {
      if (inword) { W[++nw] = word; R[nw] = pendr; pendr = 0 }
      word = ""; inword = 0
    }
    function endseg() { endword(); if (nw) analyze(1, nw); delete W; delete R; nw = 0; pendr = 0 }
    # Sets tick to the command between the backtick at i and the next
    # unescaped one, and returns the position of that one (or len + 1).
    function backtick(str, i, len,   c) {
      tick = ""
      for (i++; i <= len; i++) {
        c = substr(str, i, 1)
        if (c == "`") return i
        if (c == "\\" && index("`$\\", substr(str, i + 1, 1))) { i++; c = substr(str, i, 1) }
        tick = tick c
      }
      return len + 1
    }
    function scan(str,   i, j, c, q, len, d, sub_) {
      nw = 0; word = ""; inword = 0; q = ""; pendr = 0; len = length(str)
      for (i = 1; i <= len; i++) {
        c = substr(str, i, 1)
        if (q == "\047") {
          if (c == "\047") q = ""; else word = word c
          continue
        }
        if (q == "\"") {
          if (c == "\\" && index("\"\\$`", substr(str, i + 1, 1))) { i++; word = word substr(str, i, 1); continue }
          if (c == "\"") { q = ""; continue }
          # Command substitution inside double quotes still runs.
          # Parentheses inside quotes do not end the substitution.
          if (c == "$" && substr(str, i + 1, 1) == "(") {
            d = 1; sub_ = ""; qq = ""
            for (i += 2; i <= len; i++) {
              c = substr(str, i, 1)
              if (c == "\\" && qq != "\047") { sub_ = sub_ c substr(str, i + 1, 1); i++; continue }
              if (qq != "") { if (c == qq) qq = "" }
              else if (c == "\047" || c == "\"") qq = c
              else if (c == "(") d++
              else if (c == ")" && --d == 0) break
              sub_ = sub_ c
            }
            push(sub_); word = word "$(" sub_ ")"
            continue
          }
          if (c == "`") { i = backtick(str, i, len); push(tick); word = word "`" tick "`"; continue }
          word = word c
          continue
        }
        if (c == "\047" || c == "\"") { q = c; inword = 1; continue }
        # The text after a closing backtick continues the same command, so
        # its words are arguments. The substitution itself counts as empty:
        # with empty output, the next word would be the command. A span over
        # several lines keeps the older, stricter reading as a separator.
        if (c == "`") {
          j = backtick(str, i, len)
          if (j <= len && index(tick, "\n") == 0) { push(tick); i = j; inword = 1; continue }
        }
        if (c == "\\") { i++; if (substr(str, i, 1) != "\n") { word = word substr(str, i, 1); inword = 1 }; continue }
        if (c == "#" && !inword) { while (i < len && substr(str, i + 1, 1) != "\n") i++; continue }
        if (c ~ /[ \t]/) { endword(); continue }
        if (c == "<" || c == ">") {
          if (inword && word ~ /^[0-9]+$/) { word = ""; inword = 0 } else endword()
          d = i
          while (substr(str, i + 1, 1) ~ /[<>]/) i++
          if (substr(str, i + 1, 1) == "&") { i++; while (substr(str, i + 1, 1) ~ /[0-9-]/) i++; continue }
          # A here-string (`<<<`) is text the command reads as its input.
          pendr = (substr(str, d, i - d + 1) == "<<<") ? 2 : 1
          continue
        }
        if (c ~ /[;&|()`\n]/) { endseg(); continue }
        word = word c; inword = 1
      }
      endseg()
    }
    { buf = (NR > 1 ? buf "\n" : "") $0 }
    END {
      split("kill pkill killall killall5 skill snice tkill tgkill xkill fkill kill-port reboot poweroff halt shutdown", a, " ")
      for (k in a) KILLER[a[k]] = 1
      split("if then else elif do while until ! { } coproc", a, " ")
      for (k in a) KW[a[k]] = 1
      # Wrappers that run their arguments as a command, each with the
      # options that consume the next word.
      WRAP["sudo"] = " -u -g -C -D -p -R -r -t -U --user --group --close-from --chdir --prompt --role --type --other-user "
      WRAP["doas"] = " -u -C "
      WRAP["pkexec"] = " --user "
      WRAP["exec"] = " -a "
      WRAP["time"] = " -f -o --format --output "
      WRAP["nice"] = " -n --adjustment "
      WRAP["ionice"] = " -c -n --class --classdata "
      WRAP["stdbuf"] = " -i -o -e --input --output --error "
      split("nohup setsid builtin busybox npx bunx", a, " ")
      for (k in a) WRAP[a[k]] = ""
      split("sh bash zsh dash ksh mksh ash fish", a, " ")
      for (k in a) SHELL[a[k]] = 1
      split("stop kill restart try-restart reload-or-restart try-reload-or-restart condrestart force-reload isolate exit reboot poweroff halt kexec soft-reboot emergency rescue default switch-root suspend hibernate hybrid-sleep suspend-then-hibernate sleep", a, " ")
      for (k in a) SYSTEMCTL[a[k]] = 1
      found = 0; qn = 1; Q[1] = buf
      for (qi = 1; qi <= qn && !found; qi++) scan(Q[qi])
      exit found ? 0 : 1
    }'
}

deny_secret_command() {
  block "$ORACLE_RULE" "$ORACLE_DETAIL Do not bypass; use secrets-check for credential status."
}

deny() {
  # Legacy callers supply a filename. Deliberately do not reflect it.
  block SG-PROTECTED-PATH "$TOOL_NAME: ${BLOCK_STAGE:-file target} matches a protected path. Do not bypass; use secrets-check for credential status."
}

patch_syntax_error() {
  block SG-PATCH-SYNTAX "apply_patch line $patch_line: unsupported or malformed patch structure. Use native patch syntax without shell wrappers or appended commands."
}

check_patch_target() {
  local target="$1" operation="$2" number="$3"
  local absolute lexical resolved candidate links
  local printable='^[ -~]+$'

  # Conservatively support local, printable ASCII paths. URI syntax and
  # control/Unicode whitespace need explicit parser support before allowing.
  if [[ ! "$target" =~ $printable || "$target" == *:* ]]; then
    block SG-PATCH-PATH "apply_patch $operation at line $number: unsupported target spelling; use a local ASCII path."
  fi

  absolute="$target"
  if [[ "$absolute" != /* ]]; then
    [[ -n "$patch_cwd" ]] ||
      block SG-PATCH-CWD "apply_patch $operation at line $number: relative target requires an explicit event working directory."
    absolute="$patch_cwd/$absolute"
  fi

  # Check both lexical normalization and filesystem symlink resolution.
  # These commands inspect paths/metadata, never file contents.
  lexical="$(realpath -ms -- "$absolute" 2>/dev/null)" ||
    block SG-PATCH-RESOLVE "apply_patch $operation at line $number: target cannot be normalized."
  resolved="$(realpath -m -- "$absolute" 2>/dev/null)" ||
    block SG-PATCH-RESOLVE "apply_patch $operation at line $number: target cannot be resolved."

  for candidate in "$absolute" "$lexical" "$resolved"; do
    case "$candidate" in
      /dev|/dev/*|/proc|/proc/*|/sys|/sys/*)
        block SG-PATCH-TARGET "apply_patch $operation at line $number: device or process-filesystem target is forbidden."
        ;;
    esac
    if is_denied_path "$candidate"; then
      block SG-PATCH-TARGET "apply_patch $operation at line $number: target or resolved alias matches a protected path. Patch body text was not the reason."
    fi
  done

  if [[ -e "$resolved" ]]; then
    [[ -f "$resolved" ]] ||
      block SG-PATCH-TYPE "apply_patch $operation at line $number: target is not a regular file."
    links="$(stat -Lc '%h' -- "$resolved" 2>/dev/null)" ||
      block SG-PATCH-RESOLVE "apply_patch $operation at line $number: target metadata cannot be checked."
    [[ "$links" == 1 ]] ||
      block SG-PATCH-LINK "apply_patch $operation at line $number: multiply linked file cannot be safely classified."
  elif [[ -L "$resolved" ]]; then
    block SG-PATCH-RESOLVE "apply_patch $operation at line $number: unresolved symbolic link."
  fi
}

validate_patch_text() {
  # Conservative subset of Codex rust-v0.153.4 streaming_parser.rs:
  # https://github.com/openai/codex/blob/rust-v0.153.4/codex-rs/apply-patch/src/streaming_parser.rs
  # Unsupported remote environments and header spellings deny.
  local LC_ALL=C
  local patch_text="$1" patch_cwd="$2" line header operation target
  local mode=start need_lines=0 chunk_started=0 move_allowed=0
  local patch_line=0 printable='^[ -~]+$'

  if [[ -n "$patch_cwd" ]]; then
    [[ "$patch_cwd" == /* && "$patch_cwd" =~ $printable && "$patch_cwd" != *:* ]] ||
      block SG-PATCH-CWD "apply_patch: working directory is not a supported absolute local path."
  fi

  while IFS= read -r line || [[ -n "$line" ]]; do
    ((patch_line += 1))
    line="${line%$'\r'}"
    header="${line%"${line##*[![:space:]]}"}"

    if [[ "$mode" == start ]]; then
      [[ "$header" == "*** Begin Patch" ]] || patch_syntax_error
      mode=between
      continue
    fi
    if [[ "$mode" == end ]]; then
      [[ -z "$header" ]] || patch_syntax_error
      continue
    fi

    case "$header" in
      "*** End Patch")
        ((need_lines == 0)) || patch_syntax_error
        mode=end
        ;;
      "*** Add File: "*|"*** Update File: "*|"*** Delete File: "*)
        ((need_lines == 0)) || patch_syntax_error
        operation="${header#*** }"
        operation="${operation%% *}"
        target="${header#*: }"
        check_patch_target "$target" "$operation" "$patch_line"
        mode="$operation"
        chunk_started=0
        move_allowed=0
        if [[ "$mode" == Update ]]; then
          need_lines=1
          move_allowed=1
        fi
        ;;
      "*** Move to: "*)
        [[ "$mode" == Update && "$move_allowed" == 1 ]] || patch_syntax_error
        check_patch_target "${header#*** Move to: }" Move "$patch_line"
        move_allowed=0
        ;;
      *)
        case "$mode" in
          Add)
            [[ "$line" == +* ]] || patch_syntax_error
            ;;
          Update|AfterEof)
            case "$header" in
              "@@"|"@@ "*)
                ((need_lines == 0 || chunk_started == 0)) || patch_syntax_error
                mode=Update
                chunk_started=1
                need_lines=1
                move_allowed=0
                ;;
              "*** End of File")
                [[ "$mode" == Update && "$need_lines" == 0 ]] || patch_syntax_error
                mode=AfterEof
                ;;
              *)
                if [[ "$mode" == AfterEof ]]; then
                  [[ -z "$header" ]] || patch_syntax_error
                else
                  case "$line" in
                    +*|-*|" "*|"")
                      need_lines=0
                      chunk_started=1
                      move_allowed=0
                      ;;
                    *) patch_syntax_error ;;
                  esac
                fi
                ;;
            esac
            ;;
          *) patch_syntax_error ;;
        esac
        ;;
    esac
  done <<< "$patch_text"

  [[ "$mode" == end ]] || patch_syntax_error
}

validate_native_patch() {
  local patch_text patch_cwd

  # Unknown input fields could change the execution context. Fail closed.
  patch_text="$(printf '%s\n' "$INPUT" | jq -er '
    select(
      (.tool_input | type == "object") and
      (.tool_input | keys == ["command"]) and
      (.tool_input.command |
        type == "string" and length > 0 and index("\u0000") == null) and
      ((.cwd // "") | type == "string" and index("\u0000") == null)
    ) | .tool_input.command
  ' 2>/dev/null)" ||
    block SG-PATCH-INPUT "apply_patch: missing, invalid or unsupported input fields; expected a native patch string."

  patch_cwd="$(printf '%s\n' "$INPUT" | jq -r '.cwd // ""')"
  validate_patch_text "$patch_text" "$patch_cwd"
}

# Set PATCH_BODY_SHAPE to first, later or none. Patch headers accept trailing
# whitespace and CRLF just like validate_patch_text, but indentation remains
# significant so documentation examples are not mistaken for executable data.
classify_patch_body() {
  local text="$1" line normalized saw_content=0
  PATCH_BODY_SHAPE=none
  while IFS= read -r line || [[ -n "$line" ]]; do
    normalized="${line%$'\r'}"
    normalized="${normalized%"${normalized##*[![:space:]]}"}"
    if [[ "$normalized" == "*** Begin Patch" ]]; then
      if (( saw_content )); then PATCH_BODY_SHAPE=later; else PATCH_BODY_SHAPE=first; fi
      return
    fi
    [[ -z "$normalized" ]] || saw_content=1
  done <<< "$text"
}

# Validate patch data hidden from the ordinary Bash token scan by a heredoc.
# This deliberately recognizes apply_patch through path qualification and
# wrappers: those change how the executable is reached, not what its patch
# headers mean. Shell credential/expansion scanning still runs afterwards.
validate_shell_patch_heredocs() {
  local command="$1" event_cwd="$2"
  local LC_ALL=C
  local line marker body="" candidate patch_cwd="$event_cwd"
  local in_body=0 strip_tabs=0 cwd_ambiguous=0 cd_target remainder
  local printable='^[ -~]+$'

  while IFS= read -r line || [[ -n "$line" ]]; do
    if (( in_body )); then
      candidate="$line"
      (( strip_tabs == 0 )) || candidate="${candidate#"${candidate%%[!$'\t']*}"}"
      if [[ "$candidate" == "$marker" ]]; then
        candidate="$body"
        classify_patch_body "$candidate"
        case "$PATCH_BODY_SHAPE" in
          first)
            (( cwd_ambiguous == 0 )) ||
              block SG-PATCH-CWD "apply_patch: shell working directory cannot be determined safely."
            validate_patch_text "$candidate" "$patch_cwd"
            ;;
          later)
            block SG-PATCH-SYNTAX "apply_patch: patch data followed an unrecognized shell heredoc."
            ;;
        esac
        in_body=0
        strip_tabs=0
        body=""
      else
        body+="${body:+$'\n'}$candidate"
      fi
      continue
    fi

    # Support the simple cwd forms agents normally emit. Anything more
    # shell-like (subshells, options, quoted whitespace, pushd) is ambiguous;
    # a patch-shaped heredoc then fails closed instead of using stale state.
    if [[ "$line" =~ ^[[:space:]]*cd[[:space:]]+([^[:space:]\;\&\|]+)[[:space:]]*(\&\&[[:space:]]*(.*))?$ ]]; then
      cd_target="${BASH_REMATCH[1]}"
      remainder="${BASH_REMATCH[3]}"
      cd_target="$(expand_path "$cd_target")"
      if [[ "$cd_target" == *'$'* || "$cd_target" == *'`'* ]]; then
        cwd_ambiguous=1
      else
        [[ "$cd_target" =~ $printable && "$cd_target" != *:* ]] ||
          block SG-PATCH-CWD "apply_patch: shell working directory is not a supported local path."
        if [[ "$cd_target" != /* && -z "$patch_cwd" ]]; then
          cwd_ambiguous=1
        else
          [[ "$cd_target" == /* ]] || cd_target="$patch_cwd/$cd_target"
          patch_cwd="$(realpath -m -- "$cd_target" 2>/dev/null)" ||
            block SG-PATCH-CWD "apply_patch: shell working directory cannot be resolved."
        fi
      fi
      line="$remainder"
    elif [[ "$line" =~ (^|[[:space:]\;\&\|\(])(cd|pushd)([[:space:]]|$) ]]; then
      cwd_ambiguous=1
    fi

    classify_patch_body "$line"
    [[ "$PATCH_BODY_SHAPE" == none ]] ||
      block SG-PATCH-SYNTAX "apply_patch: patch data was not associated with a recognized shell heredoc."

    # Capture every outer shell heredoc. A body whose first non-empty line is
    # native patch syntax is validated even when it is assigned or piped into
    # apply_patch later. Nested examples inside documentation remain data.
    if [[ "$line" =~ (^|[[:space:]])\<\<(-?)[[:space:]]*[\"\']?([A-Za-z_][A-Za-z0-9_]*)[\"\']? ]]; then
      strip_tabs=0
      [[ "${BASH_REMATCH[2]}" != - ]] || strip_tabs=1
      marker="${BASH_REMATCH[3]}"
      in_body=1
    fi
  done <<< "$command"

  # An unrelated malformed heredoc is the shell's concern. A captured body
  # that already identifies itself as a patch must not evade validation.
  if (( in_body )); then
    classify_patch_body "$body"
    [[ "$PATCH_BODY_SHAPE" == none ]] ||
      block SG-PATCH-SYNTAX "apply_patch: shell heredoc is unterminated or malformed."
  fi
}

# --- Main -------------------------------------------------------------------

INPUT="$(cat)"
BLOCK_STAGE="file target"
# Malformed input must never make the hook exit non-zero: a failing PreToolUse
# hook is an error surfaced to the agent, not a clean allow. Fall through to
# "allow" instead — this hook is a guard, not a validator.
TOOL_NAME="$(echo "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null || true)"
[[ -z "$TOOL_NAME" ]] && exit 0

case "$TOOL_NAME" in
  Read|Edit|Write|MultiEdit|NotebookEdit)
    FILE_PATH="$(echo "$INPUT" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty')"
    if [[ -n "$FILE_PATH" ]] && is_denied_path "$FILE_PATH"; then
      deny "$(basename -- "$FILE_PATH")"
    fi
    ;;

  Grep|Glob)
    # Only block when targeting a specific file — EXCEPT for sensitive
    # directories: a recursive search rooted inside one surfaces the very
    # contents this hook exists to protect, so the "searching a directory
    # is fine" exemption must not apply there (review 2026-08-21).
    TARGET="$(echo "$INPUT" | jq -r '.tool_input.path // empty')"
    if [[ -n "$TARGET" ]]; then
      if in_sensitive_dir "$TARGET"; then
        deny "$(basename -- "$(expand_path "$TARGET")")"
      fi
      if [[ ! -d "$(expand_path "$TARGET")" ]] && is_denied_path "$TARGET"; then
        deny "$(basename -- "$TARGET")"
      fi
    fi
    ;;

  apply_patch)
    validate_native_patch
    ;;

  Bash)
    # Codex and Claude Code both deliver shell text in tool_input.command.
    # Native patches are validated separately above, never as shell text.
    CMD="$(echo "$INPUT" | jq -r '.tool_input.command // empty')"
    [[ -z "$CMD" ]] && exit 0

    SHELL_EVENT_CWD="$(printf '%s\n' "$INPUT" | jq -r 'if ((.cwd // "") | type) == "string" then (.cwd // "") else "" end' 2>/dev/null || true)"
    validate_shell_patch_heredocs "$CMD" "$SHELL_EVENT_CWD"

    # Only commands on the non-reader allowlist get the prose exemption.
    if command_is_prose_safe "$CMD"; then
      PROSE_MENTION_OK=1
    fi

    # Is a heredoc body EXECUTED by a shell here? Decided on the command with
    # bodies stripped, so that a body which merely quotes `sh -c ...` (a wiki
    # entry about docker exec, 2026-09-02) does not count as one.
    HEREDOC_STRIPPED="$(strip_heredoc_bodies "$CMD")"
    HEREDOC_SHELL_FED=0
    if [[ "$CMD" != "$HEREDOC_STRIPPED" ]] \
       && grep -qE '(^|[[:space:]/;&|(])(bash|sh|zsh|dash|ksh|eval|source)([[:space:]<>;&|)]|$)|(^|[[:space:];&|(])[.][[:space:]]+/(dev|proc)/' <<<"$HEREDOC_STRIPPED"; then
      HEREDOC_SHELL_FED=1
    fi

    # Pass -1 — token oracles that never name a denied file.
    #
    # Scanned on the command text that can actually reach a program or the
    # shell's expansion: quoted-marker heredoc bodies are string data unless a
    # shell runs them (unquoted markers expand, so they stay in), and quoted
    # arguments of a PATTERN_INERT_COMMANDS head are prose. Everything else is
    # the raw command, as before. See AICODINGBASESETUP-6.
    if (( HEREDOC_SHELL_FED )); then
      ORACLE_CMD="$CMD"
    else
      ORACLE_CMD="$(strip_heredoc_bodies "$CMD" quoted)"
    fi
    ORACLE_NAMES="$(blank_quoted_regions "$ORACLE_CMD" all)"
    ORACLE_EXPANSIONS="$(blank_quoted_regions "$ORACLE_CMD" single)"
    ORACLE_RULE=SG-CREDENTIAL-COMMAND
    ORACLE_DETAIL='Bash: credential-command signature matched.'
    for secret_pattern in "${SECRET_COMMAND_PATTERNS[@]}"; do
      if grep -qE "$secret_pattern" <<<"$ORACLE_NAMES"; then
        deny_secret_command
      fi
    done
    ORACLE_RULE=SG-CREDENTIAL-EXPANSION
    ORACLE_DETAIL='Bash: shell expansion of a credential variable detected.'
    for secret_pattern in "${SECRET_EXPANSION_PATTERNS[@]}"; do
      if grep -qE "$secret_pattern" <<<"$ORACLE_EXPANSIONS"; then
        deny_secret_command
      fi
    done
    ORACLE_RULE=SG-ENV-FILTER
    ORACLE_DETAIL='Bash: environment dump filtered for credential names detected.'
    for secret_pattern in "${SECRET_COMMAND_PATTERNS_I[@]}"; do
      if grep -qiE "$secret_pattern" <<<"$ORACLE_NAMES"; then
        deny_secret_command
      fi
    done
    if is_env_dump "$ORACLE_NAMES"; then
      block SG-ENV-DUMP "Bash: whole-environment or shell-variable dump detected. Do not bypass; use secrets-check for credential status."
    fi
    if is_process_cmdline_listing "$ORACLE_NAMES"; then
      block SG-PROCESS-CMDLINE "Bash: lists other processes' full command lines, which can carry secrets passed inline by deploy tools. Do not bypass; use pgrep without -a, ps -o pid,etime,comm, docker ps, or the service's log."
    fi

    # Process signals. Heredoc bodies are data (a commit message that says
    # "kill") unless a shell runs them. The one part of an unquoted-marker
    # body that does run is a command substitution, so those are appended.
    # HEREDOC_SHELL_FED alone is too broad here: `bash run.sh` after a python
    # heredoc made the python text count as shell (AICODINGBASESETUP-142). So
    # bodies that no shell reads are dropped. The command without any body is
    # scanned too, because a quote in a body must not hide what follows it.
    KILL_CMD="$HEREDOC_STRIPPED"$'\n'"$(unquoted_heredoc_bodies "$CMD" | heredoc_substitutions)"
    if is_process_kill "$KILL_CMD" \
       || { (( HEREDOC_SHELL_FED )) && is_process_kill "$(drop_unread_heredocs "$CMD")"; }; then
      block SG-PROCESS-KILL "Bash: agents never send signals to processes (owner rule 2026-11-12, after a kill ended the owner's desktop session). Stop only what this session started: the harness's own task stop, a name (docker stop <name>, docker compose down, make down), or aicoding-stop <pid> / aicoding-stop --port <port>, which refuses any process this session did not start. Anything else: ask the owner."
    fi

    # Pass 1 — every token in the whole command, not just arguments to a
    # hand-maintained list of reader commands. The old command-list approach
    # missed anything unusual (python -c, dd, a shell function, ...).
    #
    # Existence gating is deliberately asymmetric (review 2026-08-21): a
    # token that lands inside a known-sensitive directory is denied on
    # PATTERN alone. Requiring existence let two bypasses through:
    #   - `cat ~/.aicodingsetup/*` — the hook sees pre-expansion globs, no
    #     single token resolves to a file, then the shell expands at runtime;
    #   - `cd ~/.aicodingsetup && cat .secrets.env` — relative tokens were
    #     tested against this hook's CWD instead of the shell's.
    # Bare basename mentions still must exist on disk, so writing docs or
    # grepping source for ".secrets.env" stays allowed.
    #
    # The verdict on a token depends only on the token and the cwd, and each
    # check costs several forks, so a repeated word is checked once. A 10 kB
    # command would otherwise come close to the hook timeout.
    declare -A SCANNED_TOKENS=()
    scan_tokens() {
      local cmd="$1"
      local token stripped expanded base exp_cd
      local prev_cd=0 scan_cwd="$PWD" relative_to_sensitive=0 from_option=0
      while IFS= read -r token || [[ -n "$token" ]]; do
        [[ -z "$token" ]] && continue
        # An option word is inert by itself, but the value glued onto it is
        # an argument like any other. Swap the token for that value; a bare
        # flag has none and is skipped as before.
        from_option=0
        if [[ "$token" == -* ]]; then
          token="$(option_value "$token")" || continue
          [[ -z "$token" ]] && continue
          from_option=1
        fi
        stripped="${token//\"/}"
        stripped="${stripped//\'}"
        if (( prev_cd )); then
          prev_cd=0
          exp_cd="$(expand_path "$stripped")"
          [[ "$exp_cd" == /* ]] || exp_cd="$scan_cwd/$exp_cd"
          # Lexically normalize the complete shell cwd. Remembering only a
          # sensitive cwd missed `cd $HOME && cd .aicodingsetup`, nested cds,
          # and leaving a sensitive directory again.
          scan_cwd="$(realpath -m -- "$exp_cd")"
          continue
        fi
        # A quoted `cd` is documentation/data, not shell state, and neither
        # is the `cd` left over from an option like `-ccd`.
        if [[ "$token" == "cd" ]] && (( from_option == 0 )); then prev_cd=1; continue; fi
        [[ -z "${SCANNED_TOKENS["$scan_cwd|$token"]:-}" ]] || continue
        SCANNED_TOKENS["$scan_cwd|$token"]=1
        expanded="$(expand_path "$stripped")"
        relative_to_sensitive=0
        if [[ "$expanded" != /* ]]; then
          in_sensitive_dir "$scan_cwd" && relative_to_sensitive=1
          expanded="$(realpath -m -- "$scan_cwd/$expanded")"
        fi
        base="$(basename -- "${expanded%/}")"
        if in_sensitive_dir "$expanded" && ! base_is_allowed "$base" \
           && ! is_sensitive_root "$expanded"; then
          # Absolute tokens inside a sensitive dir are denied on pattern
          # alone (glob bypass). A RELATIVE token after `cd` into the dir
          # needs more care: `cat .secrets.env` must be denied but `ls` and
          # other bare command words must survive — so deny only when the
          # basename names a known-secret file or actually resolves.
          if [[ "$relative_to_sensitive" == 0 ]] \
             || basename_is_denied "$base" || [[ -e "$expanded" ]]; then
            is_quoted_prose_mention "$stripped" || deny "$base"
          fi
        fi
        [[ -e "$expanded" ]] || continue
        if is_denied_path "$expanded"; then
          is_quoted_prose_mention "$stripped" || deny "$(basename -- "$expanded")"
        fi
      # Keep quote characters until after command-word classification so a
      # quoted literal `"cd"` cannot alter cwd tracking. `stripped` above is
      # still used for path matching.
      done < <(printf '%s' "$cmd" | tr ' \t\n|;&()<>,{}' '\n')
    }

    BLOCK_STAGE="command token"
    scan_tokens "$HEREDOC_STRIPPED"

    # Pass 1b — heredoc bodies are DATA when they are written somewhere, but
    # an EXECUTION CHANNEL when the same command feeds them to a SHELL:
    # `bash <<'X' … X` runs exactly what stripping removed (review
    # 2026-08-21). When both are present, scan the raw command too. Only
    # shell interpreters count — a python heredoc whose body mentions a path
    # is overwhelmingly a string literal being written, and denying those is
    # the false positive the stripping exists to prevent.
    if (( HEREDOC_SHELL_FED )); then
      scan_tokens "$CMD"
    fi

    BLOCK_STAGE="directory content command"

    # Pass 1c — the sensitive directories THEMSELVES as arguments to content
    # commands. is_denied_path allows directories ("listing is fine"), but
    # `tar czf /tmp/a.tgz -C ~ .aicodingsetup`, `cp -r`, and
    # `find <dir> -exec cat {} ;` read bytes, not listings (review
    # 2026-08-21). `ls` and `cd` stay allowed.
    while IFS= read -r segment || [[ -n "$segment" ]]; do
      segment="${segment#"${segment%%[![:space:]]*}"}"
      segment="${segment%"${segment##*[![:space:]]}"}"
      [[ -z "$segment" ]] && continue
      seg_words=()
      seg_i=0
      seg_word=""
      seg_cmd=""
      content_cmd=""
      read -r -a seg_words <<< "$segment"
      # Resolve the real command through common wrappers and absolute paths;
      # `/bin/tar`, `command cp`, and `env find` read exactly the same bytes as
      # their previously-covered unqualified forms.
      while (( seg_i < ${#seg_words[@]} )); do
        seg_word="${seg_words[$seg_i]}"
        case "${seg_word##*/}" in
          command|builtin|sudo|doas|nohup)
            (( seg_i += 1 ))
            while (( seg_i < ${#seg_words[@]} )) && [[ "${seg_words[$seg_i]}" == -* ]]; do
              (( seg_i += 1 ))
            done
            ;;
          env)
            (( seg_i += 1 ))
            while (( seg_i < ${#seg_words[@]} )); do
              case "${seg_words[$seg_i]}" in
                -u|--unset) (( seg_i += 2 )) ;;
                -*|*=*) (( seg_i += 1 )) ;;
                *) break ;;
              esac
            done
            ;;
          *) seg_cmd="${seg_word##*/}"; break ;;
        esac
      done
      is_content=1
      for content_cmd in "${CONTENT_COMMANDS[@]}"; do
        if [[ "$seg_cmd" == "$content_cmd" ]]; then is_content=0; break; fi
      done
      (( is_content == 0 )) || continue
      while IFS= read -r token || [[ -n "$token" ]]; do
        [[ -z "$token" ]] && continue
        if [[ "$token" == -* ]]; then
          token="$(option_value "$token")" || continue
          [[ -z "$token" ]] && continue
        fi
        expanded="$(expand_path "${token//\"/}")"
        if is_sensitive_root "$expanded" || is_sensitive_root "$HOME/$expanded"; then
          deny "$(basename -- "${expanded%/}")"
        fi
      done < <(printf '%s' "$segment" | tr ' \t\n|;&()<>,{}' '\n')
    done < <(printf '%s' "$CMD" | sed -E 's/(\|\||&&|[;|&])/\n/g')

    BLOCK_STAGE="redirection target"

    # Pass 2 — redirection targets are checked on pattern alone, since the
    # file being created (`... > new.pem`) does not exist yet.
    while IFS= read -r target; do
      [[ -z "$target" ]] && continue
      if is_denied_path "$target"; then
        deny "$(basename -- "$(expand_path "$target")")"
      fi
    # `<<` is a heredoc marker, not a file — matching it here fed things like
    # `<<-'MARK'` to basename as an option and broke the hook's output.
    done < <(echo "$CMD" | grep -oE '(^|[^<>])[<>]{1,2}[[:space:]]*[^[:space:]|;&<>-][^[:space:]|;&]*' \
               | grep -vE '<<' | sed -E 's/^[^<>]?[<>]{1,2}[[:space:]]*//' || true)
    ;;
esac

exit 0
