#!/bin/bash
# phase75-monitor.sh — /dev-lifecycle Phase 7.5 reviewer-arrival monitor (Step 7.5.3a).
#
# Usage:   phase75-monitor.sh <PR-number>
# Run it from the root of the PR's worktree, as the `Monitor` tool command. SKILL.md loads this
# file from the default branch (never from the checkout), so a PR cannot change its own monitor.
#
# Inputs:
#   $1                 PR number (a positive integer). Anything else exits 2 (UNKNOWN).
#   RC_TRUSTED_STATE   from the SKILL.md config loader, exported by the caller: `present` (the
#                      default branch ships .claude/repo-config.json) or `absent` (it ships none).
#                      Unset or any other value exits 2: an unread roster is not an absent one.
#   RC_TRUSTED_CFG     the default branch's .claude/repo-config.json text (when `present`). The
#                      bot roster (`.bots[]`) and `.release_signal.shippable_globs` come from it.
#   WINDOW             optional; seconds to wait. Default: the rest of the 10-minute window since
#                      READY_AT, or 600 when READY_AT is unset (direct entry at Phase 7.5).
#   .claude/state/phase75-<PR>.env (relative to the working directory)
#                      parsed, never sourced: READY_AT, READY_ISO, READY_HEAD (written by Steps
#                      7.1 and 7.2) and PHASE75_DONE (written by this script).
#   gh                 authenticated for the current repository; `gh api` resolves {owner}/{repo}
#                      from the working directory.
#
# Outputs (stdout, one line per event; each line is a Monitor notification):
#   ARRIVED: <bot>                                    a new verdict signal from a watched bot
#   ACKNOWLEDGED (review started, no verdict yet): <bot>
#   DECLINED (refused to review — not a verdict): <bot>
#   DECLINED (green check, no review performed): <bot>
#   ALL EXPECTED ARRIVED
#   ALL REQUIRED ARRIVED (recorded for this HEAD) — proceed to Phase 8
#   NO BOT ROSTER: …  /  NO EXPECTED REVIEWERS: …    Phase 7.5 is a no-op
#   TIMEOUT — PROCEED: …  /  TIMEOUT — STOP: …
#   HEAD MOVED: <old> -> <new> — …
#   UNKNOWN: …                                        an input or a probe could not be read
# State written (appended to the state file): PHASE75_DONE=<head> on arrival, no-op or
# TIMEOUT — PROCEED; PHASE75_TIMEOUT=<head> on TIMEOUT — STOP; a READY_ISO/READY_HEAD pair when the
# head moved since the cutoff was stamped.
#
# Exit codes:
#   0  every expected reviewer arrived, a completion is already recorded for this head, nothing is
#      expected (no roster, or every bot offline or gated out), or the window closed with only
#      advisory reviewers missing (TIMEOUT — PROCEED)
#   2  UNKNOWN: bad argument, unusable state path, unread config, or a failed GitHub probe.
#      Unobserved is not absent; never read this as clean.
#   3  TIMEOUT — STOP: a blocking reviewer is still missing when the window closed
#   4  HEAD MOVED: a push landed during the watch; re-arm the monitor for the new head
case "${1:-}" in
  ''|*[!0-9]*|0*) echo "UNKNOWN: usage: phase75-monitor.sh <PR-number> (a positive integer), got '${1:-}'"; exit 2 ;;
  *) ;;  # a positive integer
esac
PR="$1"

# Emits one line per NEW required-bot signal; exits when both have arrived or the window closes.
# The window is 10 MINUTES to match the decision table above, measured from the latest summon
# (the ready flip at Step 7.1, or a Step 7.2 re-summon) — not from when this monitor happened to
# be armed. Steps 7.1 and 7.2 record READY_AT for exactly this; derive the remainder from it so a
# re-arm consumes the rest of the current window rather than a fresh one. Falls back to a full
# window when READY_AT is unset (direct entry at Phase 7.5).
# Parse what Steps 7.1/7.2 persisted and this monitor's moved-head re-anchor appended; a missing
# file means direct entry at Phase 7.5.
STATE=".claude/state/phase75-${PR}.env"
if [[ -L .claude ]] || [[ -L .claude/state ]]; then echo "UNKNOWN: .claude or .claude/state is a symlink; refusing to write Phase 7.5 state"; exit 2; fi   # see Step 7.1
[[ ! -L "$STATE" ]] || rm -f -- "$STATE"   # never read or append through a planted link
# Direct entry has no state path yet, so only a path that EXISTS with the wrong type is refused. A
# regular file at `.claude/state` or a directory at the state path both read as "no state", and
# the -10 min direct-entry cutoff below could then admit an old head's verdict (see Step 7.1).
if { [[ -e .claude ]] && [[ ! -d .claude ]]; } || { [[ -e .claude/state ]] && [[ ! -d .claude/state ]]; } \
   || { [[ -e "$STATE" ]] && [[ ! -f "$STATE" ]]; }; then
  echo "UNKNOWN: .claude or .claude/state is not a directory, or $STATE is not a regular file; refusing to read Phase 7.5 state"; exit 2
fi
# PARSE the state file; never `.`-source it. Sourcing executes whatever the file contains, and
# `.claude/state/` is ordinary worktree content — a checked-out branch, another tool, or a stale
# artifact can put shell there, and this path runs automatically before any review. Read only the
# keys this step expects and validate each one's shape; anything malformed is dropped, not run.
read_state() {  # $1 = key, $2 = validating ERE
  local key="$1" shape="$2"
  [[ -f "$STATE" ]] || return 0
  # tail -1, NOT grep -m1: two writers APPEND (`>>`) while the Step 7.1/7.2 writer truncates
  # (`>`). The completion writer appends PHASE75_DONE / PHASE75_TIMEOUT lines, and the moved-head
  # re-anchor below appends a new READY_ISO / READY_HEAD pair. So a key can repeat between
  # re-summons and the LAST line is the current one: READY_ISO and READY_HEAD rely on last-wins
  # exactly as PHASE75_DONE does. Sourcing took the last too, so this preserves the old semantics;
  # -m1 would read a stale value — for PHASE75_DONE a stale SHA that fails the head check and
  # re-arms, and for READY_ISO / READY_HEAD the superseded cutoff.
  v=$(grep -E "^$key=" "$STATE" 2>/dev/null | tail -1 | cut -d= -f2-)
  printf '%s' "$v" | grep -Eq "$shape" && printf '%s' "$v"
  # `|| true`: an absent or shape-invalid key is the NORMAL case (no completion recorded yet),
  # but the bare `grep -q && printf` above returns 1 for it. That status propagates through
  # `PHASE75_DONE=$(read_state ...)`, so if anyone ever pastes this block under `set -e` — which
  # a copy-paste snippet invites — the monitor exits 1 with ZERO output on every run. Worse, a
  # suite asserting "the false-green string is absent" still PASSES against that dead run, so the
  # assertions guarding the actual defect are exactly the ones a silent death would not catch.
  return 0
}
READY_AT=$(read_state READY_AT '^[0-9]{1,12}$')
READY_ISO=$(read_state READY_ISO '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$')
PHASE75_DONE=$(read_state PHASE75_DONE '^[0-9a-f]{40}$')
# Read the head ONCE and validate its SHAPE. Every later persist compares against it, and an
# empty value on both sides of `=` compares EQUAL — which is how the generic copy came to skip
# the whole reviewer wait when `gh pr view` failed. Three inline lookups also meant three chances
# to disagree with each other.
HEAD_SHA=$(gh pr view "$PR" --json headRefOid --jq .headRefOid 2>/dev/null)
case "$HEAD_SHA" in
  [0-9a-f]*) [[ ${#HEAD_SHA} -eq 40 ]] || HEAD_SHA="" ;;
  *) HEAD_SHA="" ;;
esac
[[ -n "$HEAD_SHA" ]] || { echo "UNKNOWN: could not read headRefOid — cannot honour or record a completion"; exit 2; }
# Bind the kept cutoff to THIS head. This is the only place that decides a moved head's cutoff:
# Step 7.2 keeps READY_ISO with its READY_HEAD unchanged, and a push can land at any point before
# this run, so without the check the new head would start with the old head's cutoff and that
# head's verdicts would satisfy the wait. A state file with READY_ lines whose READY_HEAD is not
# this head — another head, none recorded, or a READY_ISO that failed to parse — is MOVED: its cutoff is DROPPED and re-anchored below at now (see there for why no
# push-time proxy is safe). The new cutoff is persisted with its head below, so a later same-head
# re-arm (after a probe failure, say) reuses it instead of moving it again.
READY_HEAD=$(read_state READY_HEAD '^[0-9a-f]{40}$')
HEAD_MOVED=""
if grep -Eq '^READY_(AT|ISO|HEAD)=' "$STATE" 2>/dev/null && [[ "${READY_HEAD:-}" != "$HEAD_SHA" ]]; then
  READY_ISO=""; HEAD_MOVED=1
fi

# Honour a completion already recorded for THIS head SHA — otherwise re-entry re-arms a wait
# that has already succeeded. A new push changes the SHA, which correctly invalidates it.
if [[ -n "${PHASE75_DONE:-}" ]] && [[ "$PHASE75_DONE" = "$HEAD_SHA" ]]; then
  echo "ALL REQUIRED ARRIVED (recorded for this HEAD) — proceed to Phase 8"; exit 0
fi
# A moved head gets no -10 min default: that could reach back before the push and admit the old
# head's verdicts. Its cutoff is re-anchored below at now.
[[ -n "$HEAD_MOVED" ]] || READY_ISO="${READY_ISO:-$(date -u -v-10M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '-10 min' +%Y-%m-%dT%H:%M:%SZ)}"
# ADVANCE the cutoff to the newest push when that is later. Step 7.1 stamps READY_ISO at the
# flip (a Step 7.2 re-summon keeps it), but a FIX PUSH moves neither — so every review
# and completed check from before that push stays newer than the cutoff and satisfies the
# re-armed monitor before a single reviewer has looked at the new HEAD. The cycle starts at the
# newest push. ISO-8601 Z sorts lexicographically in chronological order, so this is max().
# `// empty`, matching PUSH_ISO below. Without it an empty `commits` prints the literal string
# `null`, and `null` sorts AFTER every ISO-8601 stamp — so the max() below picks it,
# READY_ISO becomes "null", and every `.createdAt > $since` goes false because "2026…" < "null".
# Nothing is then ever in-cycle: every bot reads MISSING and a blocking one produces a false
# STOP. It is the one timestamp in this block that was not shape-validated.
HEAD_ISO=$(gh pr view "$PR" --json commits | jq -r '.commits | last | .committedDate // empty' 2>/dev/null || true)
# `committedDate` is when the commit was AUTHORED locally, not when it was pushed. A fix
# committed before the old-head reviewers finish but pushed after their comments land leaves
# those comments newer than the commit stamp, so they satisfy the wait and Phase 8 starts with
# neither reviewer having seen the new HEAD. CI starts on push, so the earliest `startedAt`
# across the current head's checks is a push-time proxy — measured 21 s after `committedDate`
# on this PR's own head, i.e. reliably later.
# Read it through `gh pr checks`, not `gh pr view --json statusCheckRollup`: some tokens are
# refused the rollup field, and the `|| true` then hid that as "no push time". `gh pr checks`
# reports a check that has not started as null or as Go's zero time `0001-01-01T00:00:00Z`,
# which would sort first and win the min, so both are dropped.
# `min // empty` yields EMPTY when no check has started yet, so on a PR with no CI the cutoff
# silently degrades back to `committedDate` — authored time, not push time — which is precisely
# the gap this line exists to close. There is no better proxy available on such a PR (GraphQL
# `pushedDate` is usually null), so the degradation is accepted, not hidden: on a check-less PR,
# treat a reviewer signal timestamped between authoring and pushing as UNVERIFIED and re-summon
# rather than counting it as an arrival for the current head (a head that moved since the cutoff
# was stamped takes the moved-head path below, which fails closed at now with no started check).
PUSH_ISO=$(gh pr checks "$PR" --json startedAt \
  --jq '[.[].startedAt | select(. != null and (startswith("0001-") | not))] | min // empty' 2>/dev/null || true)
# `{ grep || true; }`: with every input empty grep exits 1, and under `set -e -o pipefail` that
# kills the monitor silently on the assignment. The `:-now` fallback below handles the empty case.
READY_ISO=$(printf '%s\n%s\n%s\n' "$READY_ISO" "$HEAD_ISO" "$PUSH_ISO" | { grep -v '^$' || true; } | sort | tail -1)
READY_ISO=${READY_ISO:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
if [[ -n "$HEAD_MOVED" ]]; then
  # READY_AT is left alone: the window still runs from the latest summon (Step 7.1/7.2).
  # Re-anchor at NOW, the time this run first saw the head. No GitHub signal says when this PR
  # adopted the head: a check's `startedAt` can predate the push (the SHA can run CI on another
  # branch first, or a run can be forged), and committedDate is author-set. Any of them can fall
  # before an old-head verdict and let it count for the new head, so none is used. The cost is
  # liveness only: a new-head verdict that landed between the push and this run reads as MISSING
  # and costs a re-summon, never a false arrival.
  READY_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  { mkdir -p "$(dirname "$STATE")" && printf 'READY_ISO=%s\nREADY_HEAD=%s\n' "$READY_ISO" "$HEAD_SHA" >> "$STATE"; } \
    || { echo "UNKNOWN: could not record the re-anchored cutoff in $STATE — refusing to wait on an unrecorded cutoff"; exit 2; }
fi
if [[ -z "${WINDOW:-}" ]]; then
  WINDOW=600
  if [[ -n "${READY_AT:-}" ]]; then
    now=$(date +%s)
    WINDOW=$(( 600 - now + READY_AT ))
  fi
fi
# A non-positive remainder means the first window is already spent — the STOP-and-resummon
# condition from the decision table, NOT a one-second window; clamping it to 1 would report a
# false timeout instantly. But do not exit on it either: exiting without querying reported a
# timeout even when every expected bot had already arrived, and a re-summon used to rewrite
# READY_ISO to a LATER stamp, so the arrivals it should have counted fell outside the new cycle
# and Phase 8 stayed unreachable (Step 7.2 now keeps READY_ISO). WINDOW=0 makes
# the loop check arrivals exactly once and then hit its deadline test, which still emits the
# STOP-and-resummon timeout whenever anyone is genuinely missing.
# WINDOW may come from the caller: accept only plain digits, so `[[`/`$(( ))` never evaluate it as an expression.
# Strip leading zeros so the digits never read as octal (Semgrep cannot parse a base prefix).
if [[ "$WINDOW" =~ ^[0-9]{1,9}$ ]]; then WINDOW=${WINDOW#"${WINDOW%%[!0]*}"}; WINDOW=${WINDOW:-0}; else WINDOW=0; fi

# The wait set comes from the ROSTER, not from a pair of logins typed into a regex. Hardcoding
# `gitar|coderabbit` released Phase 8 while `chatgpt-codex-connector` and `sonarqubecloud` were
# still in flight — the late-review race this phase exists to prevent, and one this very PR
# reproduced: Codex findings kept landing after the point the monitor would have exited.
#
# `.offline` and `.when` are the ONLY two fields that scope the wait — see
# `repo-config.reference.md`, which names them as wait-for-bots' inputs. Do NOT filter on
# `.blocking`: it belongs to the merge-gate honesty check and means "this bot's FINDINGS are
# advisory", which is a different question from "must this bot's review have arrived". Filtering
# on it drops every advisory reviewer, Codex included.
#
# WHEN_TRUE lists the conditional gates that hold for THIS PR; `always` is unconditional.
# Add `shippable` when the diff touches a `.release_signal.shippable_globs` prefix, and `active`
# when an `active`-gated bot is enabled. Keep those words in THIS COMMENT and out of the value: the
# string is `split(" ")` into live gate tokens, so an instructional placeholder containing them is
# not inert. Verified against a real roster — a verbatim placeholder pulled in a path-gated release
# classifier and an `active`-gated reviewer on a PR where neither applied, and the monitor would
# then run to timeout reporting two reviewers MISSING that were never going to arrive.
# DERIVE the conditional gates; a hardcoded "always" permanently drops every `.when == "active"`
# and path-gated bot, which silently removes real reviewers from the wait — the exact narrowing
# this block was rewritten to stop. `active` means "this bot is currently enabled", and `.offline`
# is the field that expresses unavailability, so an `active` bot not marked offline IS expected;
# if it never arrives, the roster is wrong and the timeout now names it rather than hanging
# silently. Path gates come from the diff.
WHEN_TRUE="always active"
# `probe | grep -q` reports only GREP's status, so a failed `gh pr diff` (auth, rate limit, API
# error) looks exactly like a diff that does not touch the gated path — and the gate is silently
# dropped, taking a BLOCKING reviewer out of the wait on the very PRs that need it. Capture the
# list first, fail closed on the probe, and only then test it.
files=$(gh pr diff "$PR" --name-only 2>/dev/null) \
  || { echo "UNKNOWN: could not read the PR file list — the path gate is unobserved, not absent"; exit 2; }
# THREE outcomes, not two. Collapsing them is what made the previous guard block every consumer
# repo — none of them ships a `repo-config.json` at all, so the derivation failed and Phase 7.5
# exited UNKNOWN forever:
#   absent roster        -> no reviewers are configured here; this phase is a legitimate NO-OP
#   present but garbage  -> cannot determine who to wait for; UNKNOWN, fail closed
#   present, all filtered-> nobody is expected FOR THIS PR; a no-op, but say so out loud
# Only the middle case is an error. An empty result that was correctly COMPUTED is an answer.
# The caller runs the SKILL.md config loader and exports its result: the roster is the default
# branch's (RC_TRUSTED_CFG), never the checkout's, so a PR cannot drop a blocking bot.
# RC_TRUSTED_STATE tells "the default branch has no config" (a real no-op) apart from "the
# loader never ran" (unknown). Treating the second as the first skips a blocking bot.
case "${RC_TRUSTED_STATE:-}" in
  present) CFG="$(mktemp)"; printf '%s' "$RC_TRUSTED_CFG" > "$CFG" ;;
  absent)  CFG="$(mktemp)"; rm -f "$CFG" ;;
  *) echo "UNKNOWN: the config loader did not run in this shell (RC_TRUSTED_STATE unset) — cannot tell an absent roster from an unread one"; exit 2 ;;
esac
# A no-op completion is still a COMPLETION and must leave the same evidence as the two success
# exits below. Step 7 of phase detection reads PHASE75_DONE to decide a ready PR has cleared the
# wait, so a no-op that records nothing leaves detection at REVIEW_WAIT=unknown, which routes
# straight back here — a no-op loop that never reaches Phase 8. The timeout branch below already
# states the invariant ("Persist either way so re-entry cannot re-arm"); these two exits predate
# the marker being load-bearing and are not exceptions to it.
#
# HEAD_SHA is a validated 40-hex by this point (the headRefOid guard above exits 2 otherwise), so
# this can never write an empty marker that a later run would compare equal against an unreadable
# head. mkdir here rather than relying on Step 7.1/7.2 — neither runs on direct entry at 7.5.
record_noop() { mkdir -p "$(dirname "$STATE")" && printf 'PHASE75_DONE=%s\n' "$HEAD_SHA" >> "$STATE"; }
[[ -f "$CFG" ]] || { record_noop; echo "NO BOT ROSTER: $CFG absent — no reviewers configured for this repo; Phase 7.5 is a no-op"; exit 0; }
ROSTER=$(jq -e '.bots // []' "$CFG" 2>/dev/null) \
  || { echo "UNKNOWN: $CFG exists but could not be parsed — cannot determine who to wait for"; exit 2; }
# Path gate: `shippable` holds when any changed file starts with a configured shippable prefix.
# Prefix test via awk index(), never a regex built from config values. No globs configured means
# the gate never holds, so `shippable` bots are not expected on this PR.
GLOBS=$(jq -r '(.release_signal.shippable_globs // [])[]' "$CFG") \
  || { echo "UNKNOWN: could not read .release_signal.shippable_globs from $CFG"; exit 2; }
while IFS= read -r g; do
  [[ -n "$g" ]] || continue
  if printf '%s\n' "$files" | awk -v p="$g" 'index($0, p) == 1 { f = 1 } END { exit !f }'; then
    WHEN_TRUE="$WHEN_TRUE shippable"
    break
  fi
done <<< "$GLOBS"
# GUARD the derivation. A jq failure leaves the variable EMPTY, the missing-loop iterates zero
# times, `missing` stays empty, and the monitor prints ALL EXPECTED ARRIVED and skips the entire
# reviewer wait — the same fail-open class this block exists to close, reintroduced by making the
# derivation executable. So a FAILED derivation must never be read as "nobody to wait for".
# A SUCCESSFUL one that yields nothing is a different thing entirely: it is a computed answer,
# handled by the explicit no-op below rather than by an error.
WANT=$(jq -r --arg w "$WHEN_TRUE" '
  [ (.bots // [])[] | select((.offline // false) | not)
            | select( ($w | split(" ")) as $ok | (.when // "always") | IN($ok[]) )
            | [ .match, .ci_check,
                (if (.marker // "") == "" then .login else null end),
                .name ] | flatten | map(select(. != null and . != ""))
            | unique | join("\t") ]
  | map(select(length > 0)) | unique | .[]' "$CFG") \
  || { echo "UNKNOWN: could not derive the expected reviewer set from $CFG — cannot proceed without knowing who to wait for"; exit 2; }
if [[ -z "${WANT// /}" ]]; then
  n=$(printf '%s' "$ROSTER" | jq 'length')
  if [[ "${n:-0}" -gt 0 ]]; then
    echo "NO EXPECTED REVIEWERS: the roster's $n entries are all offline or gated out for this PR — Phase 7.5 is a no-op"
  else
    echo "NO EXPECTED REVIEWERS: no bots are configured in $CFG — Phase 7.5 is a no-op"
  fi
  record_noop
  exit 0
fi
# The BLOCKING subset, same serialization. `.blocking` does not scope the WATCH — every online,
# condition-matching bot above is watched — it scopes the STOP: at the timeout, only a missing
# blocking reviewer halts the lifecycle. Derived from the same roster so the two cannot drift.
BLOCKING=$(jq -r --arg w "$WHEN_TRUE" '
  [ (.bots // [])[] | select((.offline // false) | not)
            | select( ($w | split(" ")) as $ok | (.when // "always") | IN($ok[]) )
            | select(.blocking == true)
            | [ .match, .ci_check,
                (if (.marker // "") == "" then .login else null end),
                .name ] | flatten | map(select(. != null and . != ""))
            | unique | join("\t") ]
  | map(select(length > 0)) | unique | .[]' "$CFG") \
  || { echo "UNKNOWN: could not derive the blocking reviewer subset from $CFG"; exit 2; }

# Flatten every alias for the jq surface filter — a permissive OR is correct there, since the
# per-bot grouping is enforced by the missing-set loop below, not by the filter.
WANT_FLAT=$(printf '%s\n' "$WANT" | tr '\t' '\n' | grep -v '^$' | sort -u)
# Match by SUBSTRING, never by building a regex from these values. `github-actions[bot]` is a
# character class when compiled as one: `test("github-actions[bot]")` matches `github-actionsb`,
# so an unrelated login satisfies the wait. Verified — the regex form matches it, this does not.
#
# A marker-bearing entry does NOT get to use its `.login` as an alias. `.marker` exists precisely
# because the login is SHARED — this roster has two entries ("Semgrep SAST", "Release
# Classifier") both posting as `github-actions[bot]`. Offering that login as sufficient lets any
# unrelated workflow's comment satisfy a real reviewer, which is over-matching, not waiting.
# Dropping it leaves each on {name, ci_check} — "Semgrep SAST"/"semgrep / Semgrep SAST" and
# "Release Classifier"/"Classify release impact" — both still satisfiable by their own signal,
# neither by a foreign one.
#
# This loop reads logins and check NAMES, never comment BODIES, so `.marker` itself is not
# matchable here. An entry with a marker and no `.ci_check`, `.match` or `.name` therefore has an
# EMPTY alias set, which `map(select(length > 0))` drops SILENTLY — waiting for nobody while
# appearing to wait. Fail loudly on that shape instead:
#   jq -e '[.bots[] | select((.marker//"") != "" and (.match//"") == ""
#                            and (.ci_check//"") == "" and (.name//"") == "")] | length == 0' \
#     .claude/repo-config.json
#
# Each bot contributes ALL of its identities as ALTERNATIVES — `.match`, `.ci_check`, `.login`,
# `.name` — and any one of them satisfies it. Collapsing a bot to a single key breaks the
# documented "either a check OR a comment counts" rule, because the two surfaces carry different
# strings. Measured on a real repo: SonarCloud is configured `match: sonarqubecloud`,
# `ci_check: "SonarCloud Code Analysis"`, `name: SonarCloud`, and its ACTUAL rollup name is
# `sonar / SonarCloud` — which matches neither `match` nor the configured `ci_check`, only
# `name`. Keyed on `.match` alone a check-only SonarCloud stays MISSING until a comment appears.
#
# Aliases are TAB-separated within a bot and NEWLINE-separated between bots, so the wait stays
# per-bot (all bots required, any alias sufficient) rather than degrading into "all strings
# required". This is also what keeps the shared-login case honest: two entries both post as
# `github-actions[bot]`, and their distinct `.ci_check` values ("semgrep / Semgrep SAST",
# "Classify release impact") separate them even though a login alias is common to both.
seen=""; acked=""; declined_bots=""; nv_seen=""; end=$(( $(date +%s) + WINDOW ))
while :; do
  # Scope to THIS cycle, not the whole PR. `seen` resets on every re-arm, so an unfiltered
  # query lets a Gitar or CodeRabbit signal from BEFORE the latest push satisfy the new wait —
  # the monitor exits ARRIVED while the current review has not started. Filter every source by
  # READY_ISO (the cutoff computed above) and query all three declared signal surfaces, including
  # `/pulls/${PR}/comments`, which carries inline review comments the contract counts as arrival.
  # `gh` has NO `--arg`; pipe into standalone jq, which is where it lives.
  # KEEP the required-bot filter on BOTH programs. Without it `now` carries every commenter and
  # every completed check name, and the loop emits `ARRIVED: <anyone>` — a human comment or a
  # routine `build` check reads as a reviewer arriving, which both spams notifications and can
  # satisfy the wait early. The contract is "one line per NEW REQUIRED-BOT signal".
  # `set -o pipefail` and `&&` are BOTH load-bearing. Without pipefail the substitution's status
  # is `sort -u`'s, which is 0 even when every gh call failed — the guard below would never fire
  # and a failed probe would masquerade as "no reviewers seen". Without `&&`, a group's status is
  # only its LAST pipeline, so the first gh failure stays invisible even with pipefail. And `sort`
  # is deliberately OUTSIDE the status path: piping into it re-masks everything.
  # The READY_ISO cutoff applies to REVIEWS AND COMMENTS ONLY, never to checks. A review is an
  # event in time, so scoping it to this cycle is right. A rollup entry is not: `statusCheckRollup`
  # is the CURRENT HEAD's rollup by construction, so a terminal entry there is already about the
  # code under review no matter when it finished. And it normally finishes BEFORE the flip —
  # Phase 6 must be green before Phase 7 flips the PR ready — so filtering checks by
  # `completedAt > READY_ISO` left SonarCloud, Semgrep and the Release Classifier permanently
  # MISSING and the monitor ran to timeout every time, which silently defeats the whole point of
  # widening the wait to the full roster. A push replaces the rollup, so this cannot go stale.
# A marker-bearing entry is identified by its comment BODY, and the two legs above read only
  # logins and check names — so excluding `.login` from its aliases (correct, it is shared) left it
  # with no matchable signal at all unless it happened to have a `.ci_check`. Give the loop the leg
  # it was missing: match login AND marker together, and emit that entry's own `.name`, which is
  # already in its alias set. Verified with four controls — a foreign `github-actions[bot]` comment
  # matches nothing, each marker satisfies only its own entry, and the right marker under the wrong
  # login matches nothing.
  MARKERS=$(jq -c --arg w "$WHEN_TRUE" '[ (.bots // [])[]
      | select((.offline // false) | not)
      | select( ($w | split(" ")) as $ok | (.when // "always") | IN($ok[]) )
      | select((.marker // "") != "") | {login, marker, name} ]' "$CFG") \
    || { echo "UNKNOWN: could not read the marker roster"; exit 2; }
  # Per-bot ACK patterns. A conversation comment that only announces a review has STARTED is not
  # a verdict, and counting it as one is a false green on a BLOCKING gatekeeper. Measured on a real
  # PR: Gitar answered the summon at 23:31:05Z with "On it — running a review now" and posted
  # its actual verdict at 00:16:12Z — 45 minutes later. Nothing else was missing by then, so the
  # ack alone released Phase 8, which built a reconciliation table over findings that did not yet
  # exist; §6.0 at Phase 9 then saw a complete-looking ledger. `ack_pattern` is an ONIGURUMA
  # REGEX (jq `test`), matched case-insensitively against the comment BODY — not a literal like
  # `.marker`, because bot prose reflows (an em-dash becomes a hyphen) where an HTML marker does
  # not. Err WIDE when authoring one: an over-broad pattern that also swallows the verdict makes
  # the bot never arrive, which fails closed into a loud STOP, while too narrow a pattern restores
  # the silent false green. Read the roster the same way MARKERS does, so a bot that is offline or
  # gated out of this PR contributes no pattern.
  # NON-VERDICT comment patterns, of TWO kinds. Both mean "this comment is not a review" and
  # both must be excluded from the arrival leg; they differ only in what they tell a human at
  # the timeout, which is worth keeping apart because the right response differs:
  #   ack     — the review STARTED and has not landed   (Gitar: "On it — running a review now")
  #   decline — the bot REFUSED to review               (CodeRabbit: "Draft PR not reviewed")
  # `decline_pattern` is deliberately matched against a comment BODY *and* a commit-status
  # description, because a bot refuses on whichever surface it owns and the meaning is identical.
  # That is not a hypothetical: running this monitor against live API data on a draft PR showed
  # CodeRabbit refusing a draft on BOTH — `state=success desc="Review skipped: draft pull
  # request"` AND a conversation comment carrying `skip review by coderabbit.ai`. Suppressing
  # only the status surface changed nothing there, because the comment satisfied the comment leg.
  # AUTHOR a decline_pattern out of machine markers and verbatim bot boilerplate, never loose
  # prose: a comment body is a summary OF THE DIFF and can legitimately contain words like
  # "draft" or "rate limit" when that is what the code is about.
  NONVERDICT=$(jq -c --arg w "$WHEN_TRUE" '[ (.bots // [])[]
      | select((.offline // false) | not)
      | select( ($w | split(" ")) as $ok | (.when // "always") | IN($ok[]) )
      | . as $b
      | ( [ {kind: "ack",     pattern: ($b.ack_pattern // "")},
            {kind: "decline", pattern: ($b.decline_pattern // "")} ][]
          | select(.pattern != "")
          | {logins: ([$b.login] | flatten | map(select(. != null and . != ""))
                       | map(ascii_downcase | sub("\\[bot\\]$"; ""))),
             name: $b.name, kind: .kind, pattern: .pattern} ) ]' "$CFG") \
    || { echo "UNKNOWN: could not read the non-verdict comment roster"; exit 2; }
  # Per-bot DECLINE patterns — the CHECK leg's version of the same false green, and the
  # more dangerous one, because a check is the cheapest and most obvious probe. A bot can
  # publish a TERMINAL GREEN check having reviewed nothing: CodeRabbit posts
  # `state=success description="Review skipped: draft pull request"` and
  # `state=success description="Review rate limited"`. Neither `gh pr checks` nor
  # `statusCheckRollup` carries a description at all, so both render as `pass / SUCCESS`
  # and the check leg counts them as arrival. The ONLY honest surface is the LEGACY
  # commit-statuses API — a different endpoint from check-runs, which is why widening the
  # rollup query cannot reach it. Verified live on a PR head while it was a
  # draft: `CodeRabbit state=success desc="Review skipped: draft pull request"`.
  # `.aliases` deliberately EXCLUDES `.login` — a status `context` is a check name, not a
  # login, and `github-actions[bot]` is shared, so offering it would let one workflow's
  # decline suppress an unrelated reviewer's check.
  DECLINES=$(jq -c --arg w "$WHEN_TRUE" '[ (.bots // [])[]
      | select((.offline // false) | not)
      | select( ($w | split(" ")) as $ok | (.when // "always") | IN($ok[]) )
      | select((.decline_pattern // "") != "")
      | { decline_pattern,
          aliases: ([ .match, .ci_check, .name ]
                    | map(select(. != null and . != "")) | unique) } ]' "$CFG") \
    || { echo "UNKNOWN: could not read the decline roster"; exit 2; }
  # Probe ONLY when some bot declares a pattern. A repo with none should neither pay for
  # an extra API call per tick nor acquire a new failure mode it cannot benefit from.
  DECLINED_ALIASES=""
  if [[ "$(printf '%s' "$DECLINES" | jq 'length')" -gt 0 ]]; then
    # FAIL CLOSED, unlike the advisory ack probe above. This one decides the VERDICT: if
    # the descriptions are unreadable, a decline is indistinguishable from a real review
    # and the check leg silently reverts to counting green-but-declined as arrival — the
    # exact defect. `max_by(.created_at)` rather than `first`: the newest status for a
    # context wins, and relying on the endpoint's documented reverse-chronological order
    # would make a silent ordering change flip a decline back into an arrival.
    # `select((.description // "") != "")` is load-bearing — Gitar's check description is
    # EMPTY, so treating absent-description as declined would remove the other blocking
    # gatekeeper from every arrival on a repo that runs it.
    # CAPTURE, GUARD, THEN pipe — never `$( gh ... | jq ... ) || guard`. A command
    # substitution reports only its LAST command's status, so that form reports JQ's status
    # and jq on EMPTY input exits 0 with no output. Measured: a 404/403 puts a JSON error body
    # on stdout, jq fails to index it and exits 5, and the guard fires — which is why this
    # read as covered. But a connect/DNS/timeout failure gives EMPTY stdout and rc 1, jq exits
    # 0, `DECLINED_ALIASES` is set to "" and the monitor proceeds as though nobody declined.
    # A transient network error then becomes a false ARRIVED on a BLOCKING gatekeeper, which is
    # the whole defect class this phase exists to prevent. An empty body with rc 0 is refused
    # too: only a real JSON array can be read as "no declines". Same shape as the `files=$(gh
    # pr diff ...)` guard above, and the reason that one is written that way.
    # `per_page=100`, and deliberately NOT `--paginate`. The endpoint defaults to 30 newest-first,
    # so a context buried under 30 newer statuses would drop out entirely and the miss direction
    # is a false ARRIVED. But `gh api --paginate` emits ONE JSON ARRAY PER PAGE rather than one
    # merged array, so jq would run the program once per document and `max_by` would pick a
    # per-page newest — flipping the failure the other way, into false DECLINES that STOP the
    # lifecycle on reviewers that did review. One page of 100 avoids both without needing
    # `--slurp` (not available on every `gh` this tooling runs against). The ceiling is 100
    # statuses on a single head; this repo's heads carry single digits.
    statuses_json=$(gh api "repos/{owner}/{repo}/commits/$HEAD_SHA/statuses?per_page=100") \
      || { echo "UNKNOWN: could not read commit statuses — a green-but-declined check is indistinguishable from a real review"; exit 2; }
    # Require a JSON ARRAY. An empty body with rc 0, or an object, must not be read as
    # "no declines" — that is the same fail-open the capture-and-guard above exists to close.
    printf '%s' "$statuses_json" | jq -e 'type == "array"' >/dev/null 2>&1 \
      || { echo "UNKNOWN: commit-statuses response was not a JSON array — refusing to read it as 'no declines'"; exit 2; }
    DECLINED_ALIASES=$( printf '%s' "$statuses_json" \
        | jq -r --argjson dec "$DECLINES" '
            . as $st
            | [ $dec[] as $d
                | ( [ $st[]
                      | select( ((.context // "") | ascii_downcase) as $c
                                | any($d.aliases[];
                                      . as $a | $c | contains($a | ascii_downcase)) ) ]
                    | max_by(.created_at // "") )
                | select(. != null)
                | select((.description // "") != "")
                | select((.description // "") | test($d.decline_pattern; "i"))
                | $d.aliases[] ] | unique | .[]' ) \
      || { echo "UNKNOWN: could not evaluate commit statuses (bad decline_pattern, or unexpected response shape) — a green-but-declined check is indistinguishable from a real review"; exit 2; }
  fi
  # Per-bot LOGIN sets, normalised, for EXACT matching on the three login-bearing legs.
  # Those legs used to keep any login that CONTAINED any roster alias, and the alias set
  # includes each bot's short `.match` value — so a login like `gitar-watch` satisfied blocking
  # Gitar on any comment it posted. The ack/decline exclusions cannot mitigate that: they are
  # keyed on exact login equality, so a forged account posting the literal ack text is not
  # excluded and still arrives. Substring matching is right for CHECK NAMES (SonarCloud's rollup
  # name is `sonar / SonarCloud`, matching only `.name`) and wrong for logins, which are exact
  # identifiers. `login` accepts a STRING or an ARRAY: Copilot posts inline as `Copilot` but
  # review summaries as `copilot-pull-request-reviewer[bot]`, so equality has to accept a list
  # or tightening this would make such a bot permanently unable to arrive.
  # MARKER-bearing entries are excluded deliberately, the same way `WANT` drops their `.login`:
  # `github-actions[bot]` is shared by two roster rows, so login equality would satisfy BOTH
  # from one unrelated workflow comment. They are identified by body content on the marker leg.
  # `head` carries the bot's roster `head_verdict_pattern`, read by the comment leg below.
  LOGINS=$(jq -c --arg w "$WHEN_TRUE" '[ (.bots // [])[]
      | select((.offline // false) | not)
      | select( ($w | split(" ")) as $ok | (.when // "always") | IN($ok[]) )
      | select((.marker // "") == "")
      | { name, head: (.head_verdict_pattern // ""),
          logins: ( [ .login ] | flatten | map(select(. != null and . != ""))
                    | map(ascii_downcase | sub("\\[bot\\]$"; "")) ),
          typed: ( [ .login ] | flatten | map(select(type == "string") | ascii_downcase)
                   | map(select(endswith("[bot]")) | sub("\\[bot\\]$"; "")) ) }
      | select((.logins | length) > 0) ]' "$CFG") \
    || { echo "UNKNOWN: could not derive the reviewer login set from $CFG"; exit 2; }
  # A roster login ending in `[bot]` names a GitHub App. GraphQL drops that suffix, so on the
  # GraphQL legs below a plain User account with the same bare name is indistinguishable from
  # the App by login (a User account named `sonarqubecloud` exists, and anyone may comment on a
  # public repo). For each configured App, bind the captured GraphQL node id and login to a
  # positive REST Bot identity. A missing REST row leaves that item unverified for this poll.
  TYPED=$(jq -c '[ (.bots // [])[] | [ .login ] | flatten | .[] | select(type == "string")
                   | ascii_downcase | select(endswith("[bot]")) | sub("\\[bot\\]$"; "") ] | unique' "$CFG") \
    || { echo "UNKNOWN: could not derive the App login set from $CFG"; exit 2; }
  # Capture both activity responses before checking REST actor types. All three GraphQL legs
  # below must evaluate these same responses for this poll.
  PR_VIEW=$(gh pr view "$PR" --json reviews,comments,statusCheckRollup 2>/dev/null) \
    && PR_COMMENTS=$(gh pr view "$PR" --json comments 2>/dev/null) \
    || { echo "UNKNOWN: reviewer probe failed (auth, rate limit or a failed API call) — absence here is unobserved, not confirmed"; exit 2; }   # stdout on purpose: the Monitor tool delivers stdout lines as events
  VERIFIED_APPS=$( set -o pipefail
      { gh api --paginate "repos/{owner}/{repo}/issues/${PR}/comments" \
        && gh api --paginate "repos/{owner}/{repo}/pulls/${PR}/reviews"; } \
      | jq -cs --argjson typed "$TYPED" 'reduce (.[][]
            | select(.user.type == "Bot" and (.node_id | type == "string" and length > 0))
            | {id: .node_id, login: (.user.login // "" | ascii_downcase | sub("\\[bot\\]$"; ""))}
            | select(.login as $l | $typed | index($l))) as $app ({}; .[$app.id] = $app.login)' ) \
    || { echo "UNKNOWN: impostor probe failed — cannot verify App authors for this poll"; exit 2; }
  verified_activity() {
    local activity="$1"
    printf '%s\n' "$VERIFIED_APPS" "$activity" | jq -cs --argjson typed "$TYPED" '
      .[0] as $apps | .[1]
      | def verified: (.author.login // "" | ascii_downcase | sub("\\[bot\\]$"; "")) as $login
          | ($typed | index($login)) == null or ($apps[.id // ""] == $login);
        .comments |= map(select(verified))
        | if has("reviews") then .reviews |= map(select(verified)) else . end'
  }
  PR_VIEW=$(verified_activity "$PR_VIEW") && PR_COMMENTS=$(verified_activity "$PR_COMMENTS") \
    || { echo "UNKNOWN: could not verify reviewer activity against REST identities"; exit 2; }
  now=$( set -o pipefail
         { printf '%s' "$PR_VIEW" \
             | jq -r --arg since "$READY_ISO" --arg want "$WANT_FLAT" --argjson nv "$NONVERDICT" \
                     --arg declined "$DECLINED_ALIASES" --arg head "$HEAD_SHA" \
                     --argjson logins "$LOGINS" '
                 # NORMALISE before comparing logins. `gh pr view --json comments` is GRAPHQL,
                 # and GraphQL `Actor.login` OMITS the `[bot]` suffix that REST returns and that
                 # the roster carries: measured on a real PR, GraphQL says `coderabbitai` where
                 # REST and `.login` say `coderabbitai[bot]`. Any raw equality test against the
                 # roster therefore matches NOTHING on live data while looking perfectly correct,
                 # and it fails SILENTLY — the comment is simply never excluded. Substring
                 # matching on the WANT side hides this (a bot arrives via its `match` alias), so
                 # only the equality-based legs are affected: this one and the marker leg below.
                 def norm: (. // "") | ascii_downcase | sub("\\[bot\\]$"; "");
                 # EXACT login equality, emitting the BOT NAME rather than the raw login.
                 # `.name` is always one of the bot aliases, so the downstream WANT filter and
                 # `absent_in` still pair it correctly — while a login that merely CONTAINS an
                 # alias now matches nobody.
                 def who($login): ($logins[] | select(.logins | index(($login | norm))) | .name);
                 # A comment EDITED in place keeps its old createdAt, so it can never clear the
                 # cutoff: Codex creates its status table ~10 s after the ready flip and rewrites
                 # it to Completed minutes later. This lets such a comment in when ANY match of the
                 # head_verdict_pattern of that bot (matched globally, one match per table row)
                 # captures, as group 1, a commit SHA of 7+ hex that prefixes the current head.
                 # Testing only the first or last match would misread a table whose other rows
                 # sit at older commits. The SHA is the freshness proof, which updated_at
                 # cannot be: a table naming an older commit stays out. The ack
                 # exclusion below still applies, so a Running row still keeps it out.
                 def at_head($c): any($logins[]; . as $b
                     | $b.head != "" and ($b.logins | index(($c.author.login | norm)))
                     and ([ ($c.body // "") | match($b.head; "gi") | .captures[0].string // ""
                            | ascii_downcase ]
                          | any(. as $s | ($s | length) >= 7 and ($head | startswith($s)))));
                 # A review also binds to its COMMIT: one submitted after a push but for the
                 # superseded head (an in-flight review finishing late) is not about this head.
                 [ (.reviews[]?
                                     | select(.submittedAt  > $since and (.commit.oid // "") == $head)
                                     | who(.author.login)),
                   (.comments[]?
                                     | select(.createdAt    > $since or at_head(.))
                      | . as $c
                      # BIND the ack element before piping. `|` rebinds `.`, so a bare
                      # `.ack_pattern` inside `($c.body | test(.ack_pattern))` resolves against
                      # the BODY STRING and jq aborts with "cannot index string" — which the
                      # surrounding `2>/dev/null` then renders as a probe failure, i.e. the whole
                      # wait exits UNKNOWN on any PR where an ack-emitting bot has commented.
                      | select( $nv | any(. as $p | ($p.logins | index($c.author.login | norm)) != null
                                          and (($c.body // "") | test($p.pattern; "i"))) | not )
                      | who(.author.login)),
                   (.statusCheckRollup[]?
                      # `statusCheckRollup` is a GraphQL UNION, and its two members disagree
                      # about which field holds what:
                      #   CheckRun      -> .name    + .conclusion   (.state is null)
                      #   StatusContext -> .context + .state        (.conclusion is NULL)
                      # Keying on `.conclusion` / `.name` therefore drops every StatusContext
                      # SILENTLY. Measured on a real PR: 47 CheckRun entries and exactly ONE
                      # StatusContext — CodeRabbit, a `blocking: true` gatekeeper there. The monitor
                      # could not perceive its check at all, so it would burn both windows and
                      # STOP on a reviewer that had already reported. A blocking gate that fails
                      # on a reviewer it structurally cannot see is worse than no gate.
                      #
                      # TERMINALITY is per-member and must NOT be collapsed to
                      # `(.conclusion // .state) != ""`. An in-flight CheckRun has a NULL
                      # conclusion and is excluded by emptiness, but an in-flight StatusContext
                      # carries the STRING "PENDING" in the very field that form reads — so the
                      # The GraphQL enum has FIVE values, not the four the REST API lists: EXPECTED,
                      # ERROR, FAILURE, PENDING, SUCCESS (verified against the schema, not
                      # memory). EXPECTED means "configured but not yet reported" and is
                      # NON-terminal, so its omission below is deliberate — do not "complete"
                      # the set by adding it. Only ERROR, FAILURE and SUCCESS are terminal.
                      # obvious union fix makes every running status reviewer arrive instantly,
                      # trading one false green for another. The CodeRabbit entry on that PR
                      # read PENDING while its review ran. Name the terminal states explicitly.
                      # NOTE: no apostrophes in these jq comments — the whole program is wrapped
                      # in a single-quoted shell string, so one would end it and break BASH, not jq.
                      | select( ((.conclusion // "") != "")
                                or ((.state // "") | IN("SUCCESS", "FAILURE", "ERROR")) )
                      | (.name // .context) | select(. != null)
                      # DROP a rollup entry whose bot posted a DECLINE on this head. Scoped
                      # to THIS leg only, never to the bot: a declined bot that later posts a
                      # real verdict comment or a formal review still arrives on that
                      # evidence, which is correct — those surfaces move only when it
                      # actually reviews, whereas a green check can be a refusal.
                      | select( . as $n
                                | [ $declined | split("\n")[] | select(length > 0) ]
                                | any(. as $a | ($n | ascii_downcase)
                                      | contains($a | ascii_downcase)) | not )) ]
                 | map(select(. as $s | ($want|split("\n"))
                       | any(. as $w | ($s|ascii_downcase) | contains($w|ascii_downcase)))) | .[]' \
           && printf '%s' "$PR_COMMENTS" \
             | jq -r --arg since "$READY_ISO" --argjson markers "$MARKERS" '
                 # Same GraphQL-vs-REST login normalisation as the arrival leg above, and this
                 # leg is where the mismatch was ORIGINALLY latent: `.login` is
                 # `github-actions[bot]` for both marker-bearing entries, GraphQL reports
                 # `github-actions`, so the equality never held and the marker leg matched
                 # nothing on any real PR. Semgrep SAST and the Release Classifier were
                 # reachable only by their `ci_check`, silently — a comment-only arrival for
                 # either was impossible. Found by running this monitor against live API data
                 # on a real PR while fixing the ack leg; fixed here rather than deferred,
                 # because it is the same defect in the same function.
                 def norm: (. // "") | ascii_downcase | sub("\\[bot\\]$"; "");
                 [ .comments[]?
                     | select(.createdAt > $since) | . as $c | $markers[] as $m
                     | select(($c.author.login | norm) == ($m.login | norm)
                              and (($c.body // "") | contains($m.marker)))
                     | $m.name ] | unique | .[]' \
           && gh api --paginate "repos/{owner}/{repo}/pulls/${PR}/comments" \
             | jq -r --argjson logins "$LOGINS" --arg since "$READY_ISO" '
                 # Same exact-equality rule as the other two login legs. This endpoint is REST,
                 # so logins arrive WITH the `[bot]` suffix; `norm` strips it on both sides,
                 # and a login that names an App (`.typed`) must also be a Bot account.
                 def norm: (. // "") | ascii_downcase | sub("\\[bot\\]$"; "");
                 [ .[] | select(.created_at > $since) | . as $c
                     | $logins[] | select(.logins | index(($c.user.login | norm)))
                     | select((.typed | index(($c.user.login | norm))) == null or $c.user.type == "Bot")
                     | .name ]
                 | unique | .[]'
         } 2>/dev/null ) || { echo "UNKNOWN: reviewer probe failed (auth, rate limit or a failed API call) — absence here is unobserved, not confirmed"; exit 2; }
  now=$(printf '%s\n' "$now" | sort -u)
  # An ack IS a signal — it proves the bot exists, is online, and did not filter this PR out —
  # it is just not an ARRIVAL. Probe it separately, and ADVISORILY: unlike the three arrival legs
  # above, a failed ack probe degrades the timeout MESSAGE and never the verdict, so it must not
  # exit 2. Losing it costs the "acknowledged but never delivered" wording; nothing else.
  nv_now=$( printf '%s' "$PR_COMMENTS" \
      | jq -r --arg since "$READY_ISO" --argjson nv "$NONVERDICT" '
          def norm: (. // "") | ascii_downcase | sub("\\[bot\\]$"; "");
          [ .comments[]?
              | select(.createdAt > $since) | . as $c | $nv[] as $p
              | select(($p.logins | index($c.author.login | norm)) != null
                       and (($c.body // "") | test($p.pattern; "i")))
              | "\($p.kind)\t\($p.name)" ] | unique | .[]' 2>/dev/null ) || nv_now=""
  # RE-READ the head AFTER THE LAST PROBE of this tick, and keep it last: no API read may follow
  # it before the verdict is persisted. HEAD_SHA and the cutoff are fixed when the monitor starts,
  # so after a push mid-wait every leg can count a review of the superseded head, and `at_head`
  # can admit a Completed table that names it. Checking after every read means a push that lands
  # during ANY probe is caught, including the last read of inline comments above. A push
  # after this check is the same race as a push just after the monitor exits, and re-entry covers
  # both: PHASE75_DONE records the old SHA, which no longer matches. Record nothing here.
  # Shape-check it exactly as HEAD_SHA was at the top: a read that succeeds but prints `null` or
  # nothing is an UNREADABLE head, not a moved one, and must not be reported as HEAD MOVED.
  cur_head=$(gh pr view "$PR" --json headRefOid --jq .headRefOid 2>/dev/null) || cur_head=""
  case "$cur_head" in
    [0-9a-f]*) [[ ${#cur_head} -eq 40 ]] || cur_head="" ;;
    *) cur_head="" ;;
  esac
  [[ -n "$cur_head" ]] \
    || { echo "UNKNOWN: could not re-read headRefOid — cannot tell whether these signals are for the current head"; exit 2; }
  if [[ "$cur_head" != "$HEAD_SHA" ]]; then
    echo "HEAD MOVED: $HEAD_SHA -> $cur_head — signals from this tick are discarded; re-arm this monitor for the new head"
    exit 4
  fi
  # `acked` / `declined_bots` are NEWLINE-separated and compared with `grep -Fxq`, not
  # space-separated like `seen`. Roster names contain spaces ("Semgrep SAST", "Release
  # Classifier"), and these accumulators are ITERATED at the timeout — a space-split would
  # emit "Semgrep" and "SAST" as two bots. Dedupe on kind+name, never on name alone: a bot
  # that acks and then declines has said two different things and both are worth one line.
  while IFS=$(printf '\t') read -r kind nm; do
    [[ -n "${nm:-}" ]] || continue
    printf '%s\n' "$nv_seen" | grep -Fxq "$kind:$nm" && continue
    nv_seen=$(printf '%s\n%s' "$nv_seen" "$kind:$nm")
    case "$kind" in
      ack)     echo "ACKNOWLEDGED (review started, no verdict yet): $nm"
               acked=$(printf '%s\n%s' "$acked" "$nm") ;;
      decline) echo "DECLINED (refused to review — not a verdict): $nm"
               declined_bots=$(printf '%s\n%s' "$declined_bots" "$nm") ;;
      *) ;;  # the ack probe emits only ack and decline kinds
    esac
  done <<< "$nv_now"
  # A STATUS-surface decline belongs in the same set, so the timeout reports it identically.
  # `.name` is always one of a bot's aliases, so intersect the alias list with the roster's
  # names rather than plumbing a second list out of the statuses probe.
  if [[ -n "$DECLINED_ALIASES" ]]; then
    while IFS= read -r nm; do
      [[ -n "$nm" ]] || continue
      printf '%s\n' "$DECLINED_ALIASES" | grep -Fxq "$nm" || continue
      printf '%s\n' "$declined_bots" | grep -Fxq "$nm" && continue
      echo "DECLINED (green check, no review performed): $nm"
      declined_bots=$(printf '%s\n%s' "$declined_bots" "$nm")
    done <<< "$(jq -r '[ (.bots // [])[] | .name // empty ] | .[]' "$CFG")"
  fi
  # Iterate LINE-WISE, never word-wise. `for s in $now` relies on unquoted word-splitting,
  # which bash performs and **zsh does not** — under zsh the loop runs ONCE with the whole
  # newline-joined list, so two simultaneous arrivals emit one notification containing both
  # names and the dedupe key becomes the joined string. This is the same trap Step 2.5
  # documents at length; a here-string `while read` is correct under both shells.
  while IFS= read -r s; do
    [[ -n "$s" ]] || continue
    case " $seen " in
      *" $s "*) ;;
      *) echo "ARRIVED: $s"; seen="$seen $s" ;;
    esac
  done <<< "$now"
  # Case-FOLD before testing. The jq above matches case-insensitively, so `seen` holds whatever
  # casing the source used — a status check contributes `Gitar` / `CodeRabbit`, a login
  # contributes `gitar-bot`. A shell `case` is case-SENSITIVE, so testing the raw value against
  # lowercase patterns never fires on the check-only path and the monitor runs to timeout.
  lower=$(printf '%s' "$seen" | tr '[:upper:]' '[:lower:]')
  # PERSIST the verdict before breaking. On exit the harness re-invokes and detection reruns;
  # if detection cannot see the same signals this monitor used, it maps straight back to Phase
  # 7.5 and the monitor re-arms on a wait that already succeeded. Record it against the head SHA.
  # ONE line per bot, aliases tab-separated: the bot is satisfied when ANY alias is seen.
  # Any ONE alias satisfies a bot; every bot in the set is required. Factored so the timeout can
  # ask the same question of the BLOCKING subset without a second copy of the matching rules.
  absent_in() {
    local wanted="$1"
    out=""
    while IFS= read -r want; do
      [[ -n "$want" ]] || continue
      hit=0
      while IFS= read -r alias; do
        [[ -n "$alias" ]] || continue
        a=$(printf '%s' "$alias" | tr '[:upper:]' '[:lower:]')
        case "$lower" in
          *"$a"*) hit=1; break ;;
        esac
      done <<< "$(printf '%s' "$want" | tr '\t' '\n')"
      [[ "$hit" -eq 1 ]] || out="$out [$(printf '%s' "$want" | tr '\t' '/')]"
    done <<< "$wanted"
    printf '%s' "$out"
  }
  missing=$(absent_in "$WANT")
  # `missing` drives the WAIT. Only a REQUIRED bot drives the STOP — see the decision table's
  # two-axes note. At the timeout below, an optional bot still in `missing` is logged and the
  # lifecycle proceeds; a required one takes the re-summon path.
  if [[ -z "${missing// /}" ]]; then
    printf 'PHASE75_DONE=%s\n' "$HEAD_SHA" >> "$STATE"
    echo "ALL EXPECTED ARRIVED"; break
  fi
  if [[ "$(date +%s)" -ge "$end" ]]; then
    # `.blocking` decides the STOP. Ask the SAME question of the blocking subset: a non-blocking
    # reviewer still absent is reported and the lifecycle proceeds, because waiting on a bot whose
    # findings are advisory converts a quality signal into an availability dependency. A blocking
    # one still absent halts. Persist either way so re-entry cannot re-arm an expired window.
    missing_blocking=$(absent_in "$BLOCKING")
    # SPLIT the missing set by whether the bot acknowledged. "Acknowledged but never delivered"
    # and "never arrived" warrant different human responses, and the STOP block's four causes
    # (not configured, offline, filtered this PR out, silent quota wall) are ALL disproved by an
    # ack — reporting both as absent sends the developer to audit a configuration that is
    # provably fine. A bot's own `.name` is always one of its `WANT` aliases, so a substring
    # test against the rendered missing list is sufficient to pair them.
    lower_missing=$(printf '%s' "$missing" | tr '[:upper:]' '[:lower:]')
    still_missing() {  # $1 = newline-separated bot names -> those still absent
      local names="$1"
      out=""
      while IFS= read -r a; do
        [[ -n "$a" ]] || continue
        al=$(printf '%s' "$a" | tr '[:upper:]' '[:lower:]')
        case "$lower_missing" in
          *"$al"*) out="$out $a" ;;
        esac
      done <<< "$names"
      printf '%s' "$out"
    }
    acked_missing=$(still_missing "$acked")
    declined_missing=$(still_missing "$declined_bots")
    ACKNOTE=""
    [[ -n "${acked_missing// /}" ]] && ACKNOTE=" (acknowledged but never delivered:$acked_missing)"
    # A REFUSAL is not an absence and not a stall. It is the bot answering "no", which the
    # developer resolves by removing the reason (flip the draft ready, wait out the limiter,
    # re-summon) — never by auditing configuration. Reported separately for that reason.
    [[ -n "${declined_missing// /}" ]] && ACKNOTE="$ACKNOTE (declined without reviewing:$declined_missing)"
    if [[ -n "${missing_blocking// /}" ]]; then
      printf 'PHASE75_TIMEOUT=%s\n' "$HEAD_SHA" >> "$STATE"
      echo "TIMEOUT — STOP: blocking reviewers missing:$missing_blocking$ACKNOTE (all still missing:$missing) — seen:[$seen]"
      exit 3
    fi
    printf 'PHASE75_DONE=%s\n' "$HEAD_SHA" >> "$STATE"
    echo "TIMEOUT — PROCEED: every blocking reviewer arrived; only advisory reviewers missing:$missing$ACKNOTE — seen:[$seen]"
    exit 0
  fi
  sleep 30
done
exit 0
