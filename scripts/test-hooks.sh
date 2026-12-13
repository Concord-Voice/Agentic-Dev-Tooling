#!/usr/bin/env bash
# Harness for the generalized hooks. Drives each via stdin JSON, asserts exit
# code + stderr, with and without a .claude/repo-config.json.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
HOOKS_DIR="${HOOKS_DIR:-$HERE/../plugins/guardrails/hooks}"   # override for repos where hooks don't live at plugins/guardrails/hooks
HOOKS="$(cd "$HOOKS_DIR" 2>/dev/null && pwd)"
[ -n "$HOOKS" ] && [ -d "$HOOKS" ] || { echo "FAIL: cannot resolve hooks dir ($HOOKS_DIR)" >&2; exit 1; }
fail() { echo "FAIL: $*" >&2; exit 1; }
# Run hooks with the interpreter their shebang names (bash 3.2 on macOS), not the PATH bash.
HOOK_BASH=/bin/bash; [[ -x "$HOOK_BASH" ]] || HOOK_BASH=bash
BASH_INPUT='{tool_name:"Bash",tool_input:{command:$c}}'   # jq filter: a Bash tool call for --arg c
fp_json() { local p=$1; jq -nc --arg p "$p" '{tool_input:{file_path:$p}}'; }   # file_path-only hook input
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/.claude"
run() { # run <hook> <file_path> ; echoes "rc|stderr", uses CLAUDE_PROJECT_DIR=$TMP
  local hook="$1" fp="$2" err rc
  err="$(CLAUDE_PROJECT_DIR="$TMP" "$HOOK_BASH" "$HOOKS/$hook" <<<"$(fp_json "$fp")" 2>&1 >/dev/null)"; rc=$?
  printf '%s|%s' "$rc" "$err"
}
ctx() { # ctx <hook> <event> <stdin-json> ; echoes "rc|additionalContext"; fails on stderr or bad JSON
  local hook="$1" ev="$2" in="$3" out err rc
  out="$(CLAUDE_PROJECT_DIR="${PROJ:-$TMP}" "$HOOK_BASH" "$HOOKS/$hook" <<<"$in" 2>"$TMP/ctx.err")"; rc=$?; err="$(cat "$TMP/ctx.err")"
  [[ -z "$err" ]] || fail "$hook: wrote to stderr, which Claude never sees on exit 0: $err"
  if [[ -n "$out" ]]; then
    jq -e --arg ev "$ev" '.hookSpecificOutput.hookEventName == $ev and (.hookSpecificOutput.additionalContext|type=="string")' <<<"$out" >/dev/null \
      || fail "$hook: stdout is not hookSpecificOutput JSON for $ev: $out"
    out="$(jq -r '.hookSpecificOutput.additionalContext' <<<"$out")"
  fi
  printf '%s|%s' "$rc" "$out"
}

# ---- No config present: protect-sensitive allows everything; test-reminder silent ----
rm -f "$TMP/.claude/repo-config.json"
[ "$(run protect-sensitive.sh services/auth/login.go)" = "0|" ] || fail "protect: no-config should allow (rc0, no stderr)"
[[ "$(ctx test-reminder.sh PostToolUse "$(fp_json src/foo.go)")" = "0|" ]] || fail "test-reminder: no-config should be silent"

# ---- With config: protect-sensitive blocks a matching pattern, allows a non-match ----
cat > "$TMP/.claude/repo-config.json" <<'JSON'
{ "hooks": {
  "protected_patterns": ["/auth/","tokenManager"],
  "test_reminders": [ {"regex":"migrations/.*\\.sql$","message":"MIGRATION-REMINDER","stop":true} ],
  "test_paths": { "source_ext":["go"], "skip_ext":["md"], "test_skip_re":"_test\\.go$", "remaps":[], "docs_reminder":"DOCS-REMINDER" }
} }
JSON
out="$(run protect-sensitive.sh "$TMP/services/auth/login.go")"; [ "${out%%|*}" = "2" ] || fail "protect: should BLOCK /auth/ (got $out)"
echo "$out" | grep -q "BLOCKED" || fail "protect: missing BLOCKED message"
[ "$(run protect-sensitive.sh "$TMP/src/util.go")" = "0|" ] || fail "protect: non-match should allow"

# ---- test-reminder: reads its config from the default branch only ----
# A git fixture whose origin/HEAD carries the config above; its working tree carries a different,
# PR-controlled copy that must never reach the model.
REM="$TMP/rem"; mkdir -p "$REM/.claude"; cp "$TMP/.claude/repo-config.json" "$REM/.claude/repo-config.json"
git -C "$REM" init -q && git -C "$REM" add -f .claude/repo-config.json \
  && git -C "$REM" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --no-verify -m cfg \
  && git -C "$REM" update-ref refs/remotes/origin/main HEAD \
  && git -C "$REM" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || fail "reminder: cannot build the git fixture"
jq '.hooks.test_reminders = [{"regex":".*","message":"INJECTED-FROM-WORKTREE","stop":true}]' "$TMP/.claude/repo-config.json" > "$REM/.claude/repo-config.json"
export PROJ="$REM"
[[ "$(PROJ="$TMP" ctx test-reminder.sh PostToolUse "$(fp_json "$TMP/src/widget.go")")" = "0|" ]] || fail "reminder: a working-tree config without a default branch must be ignored"

# ---- test-reminder: domain reminder + stop; docs reminder + coverage nag ----
out="$(ctx test-reminder.sh PostToolUse "$(fp_json "$TMP/db/migrations/001_x.sql")")"; echo "$out" | grep -q "MIGRATION-REMINDER" || fail "reminder: migration rule didn't fire"
out="$(ctx test-reminder.sh PostToolUse "$(fp_json "$TMP/src/widget.go")")"; echo "$out" | grep -q "DOCS-REMINDER" || fail "reminder: docs reminder didn't fire"; echo "$out" | grep -q "No test found for widget.go; expected .*widget_test.go" || fail "reminder: coverage nag missing"
mkdir -p "$TMP/src"; : > "$TMP/src/covered_test.go"
out="$(ctx test-reminder.sh PostToolUse "$(fp_json "$TMP/src/covered.go")")"; echo "$out" | grep -q "No test found" && fail "reminder: nagged although the test exists"
[[ "$(ctx test-reminder.sh PostToolUse "$(fp_json "$TMP/README.md")")" = "0|" ]] || fail "reminder: skip_ext md should be silent"
ctx test-reminder.sh PostToolUse "$(fp_json "$TMP/src/widget.go")" | grep -q INJECTED && fail "reminder: working-tree config reached the model"
unset PROJ

# ---- issue-creation-nudge: UserPromptSubmit context on stdout, silent otherwise ----
nudge() { local prompt="$1"; ctx issue-creation-nudge.sh UserPromptSubmit "$(jq -nc --arg p "$prompt" '{prompt:$p}')"; }
nudge "please create a new issue for the login bug" | grep -q "^0|Use /issue-creation" || fail "nudge: intent prompt should add context"
[[ "$(nudge "look at issue #123")" = "0|" ]] || fail "nudge: mention of an existing issue should be silent"
[[ "$(nudge "/issue-creation login bug")" = "0|" ]] || fail "nudge: direct /issue-creation should be silent"

# ---- destructive-commands: enforced in the hook, not only by a settings deny list ----
dc() { local cmd=$1; printf '{"tool_input":{"command":"%s"}}' "$cmd" | "$HOOK_BASH" "$HOOKS/destructive-commands.sh" >/dev/null 2>&1; echo $?; }
for c in "git push --force origin main" "git push -f" "git reset --hard HEAD~1" "git clean -fd" "rm -rf build" "cd x && rm -r y" "git checkout -- ." \
         "git push origin +main" "git push origin b -fu" "git restore --staged --worktree ." "rm --recursive x" \
         "rm -f -r x" "git checkout -- ./" "git checkout HEAD -- ." "git restore ." "git clean --force" "find . | xargs rm -rf" "bash -c \\\"rm -rf build\\\"" "sh -c 'git reset --hard'" \
         "git diff --staged && git restore ." "git restore --staged . && git restore ." "git restore \\\".\\\"" "git restore '.'" \
         "git commit -m \\\"don't\\\" && git reset --hard && git commit -m \\\"it's\\\"" "echo \\\"\$(rm -rf x)\\\"" \
         "git restore --staged --worktree=true ." "git restore -SW ." \
         "git -C /tmp/x reset --hard HEAD" "git -c advice.detachedHead=false reset --hard" "git --no-pager push -f" \
         "env git reset --hard" "sudo git reset --hard" "time git push -f" "/usr/bin/git reset --hard" "GIT_DIR=.git git reset --hard" \
         "{ git reset --hard; }" "if true; then git reset --hard; fi" "! git reset --hard" "ls | xargs git push -f" \
         "git -C \\\"/tmp/a b\\\" reset --hard" "git --work-tree . reset --hard" "bash -lc \\\"rm -rf x\\\"" "find . -name x -exec rm -rf {} +" "/bin/rm -rf x" 'bash -c \"echo \\\"a\\\" && rm -rf x\"' \
         "git -c user.name=\\\"A B\\\" push --force" "git -c alias.x='a b' reset --hard" \
         "timeout 60 rm -rf build" "nice rm -rf build" "sudo -u root rm -rf build" "doas rm -rf build" \
         "xargs -I{} rm -rf {} < list" "if rm -rf build; then :; fi" "while rm -rf build; do :; done" \
         "eval rm -rf build" "echo rm -rf build | sh" "find . -ok rm -rf {} \\;" "parallel rm -rf ::: a b" \
         "timeout 5 bash -c 'rm -rf build'" "sudo -u root bash -c 'rm -rf build'" "bash -e -c 'rm -rf build'" \
         "find . -exec sh -c 'rm -rf x' _ {} \\;" "git commit -m 'Document bash -c \\\"rm -rf build\\\"'"; do
  [ "$(dc "$c")" = 2 ] || fail "destructive: should block: $c"
done
for c in "git push --force-with-lease origin b" "git push -u origin b" "git reset --soft HEAD~1" "rm file.txt" "git checkout -- src/a.ts" "npm run format" \
         "git commit -m 'fix git reset --hard docs'" "git commit -m 'document git push --force handling'" \
         "git push --force-with-lease --force-if-includes origin topic" "git restore --staged ." \
         "git commit -m 'Prevent rm -rf from running'" "git -C \\\"/tmp/a b\\\" status" "time make test" "git -c user.name=\\\"A B\\\" status" \
         "git rm -r --cached node_modules" "git -C sub rm -r old"; do
  [ "$(dc "$c")" = 0 ] || fail "destructive: should allow: $c"
done

# ---- auto-format: empty/absent file path is a clean no-op ----
[ "$(run auto-format.sh "")" = "0|" ] || fail "auto-format: empty path should no-op"

# ---- auto-format: never fetch prettier through npx; only the installed binary runs ----
mkdir -p "$TMP/fmt/bin"; printf '{}\n' > "$TMP/fmt/.prettierrc"; printf 'x\n' > "$TMP/fmt/a.md"
printf '#!/bin/sh\ntouch "%s/npx-ran"\n' "$TMP/fmt" > "$TMP/fmt/bin/npx"; chmod +x "$TMP/fmt/bin/npx"
PATH="$TMP/fmt/bin:$PATH" run auto-format.sh "$TMP/fmt/a.md" >/dev/null
[ ! -e "$TMP/fmt/npx-ran" ] || fail "auto-format: ran npx with no installed prettier"
mkdir -p "$TMP/fmt/node_modules/.bin"
printf '#!/bin/sh\ntouch "%s/prettier-ran"\n' "$TMP/fmt" > "$TMP/fmt/node_modules/.bin/prettier"; chmod +x "$TMP/fmt/node_modules/.bin/prettier"
run auto-format.sh "$TMP/fmt/a.md" >/dev/null
[ -e "$TMP/fmt/prettier-ran" ] || fail "auto-format: installed prettier did not run"
# A hoisted install in an ancestor between the config dir and REPO_ROOT is found.
mkdir -p "$TMP/ws/pkg" "$TMP/ws/node_modules/.bin"; printf '{}\n' > "$TMP/ws/pkg/.prettierrc"; printf 'x\n' > "$TMP/ws/pkg/a.md"
printf '#!/bin/sh\ntouch "%s/hoisted-ran"\n' "$TMP/ws" > "$TMP/ws/node_modules/.bin/prettier"; chmod +x "$TMP/ws/node_modules/.bin/prettier"
run auto-format.sh "$TMP/ws/pkg/a.md" >/dev/null
[ -e "$TMP/ws/hoisted-ran" ] || fail "auto-format: hoisted prettier in an intermediate dir did not run"

# ---- protect-applied-migrations: no migrations dir in the repo => nothing to
# protect, allow (rc0, no stderr) — regression test for the fail-open fix:
# realpath used to fail closed and block EVERY Edit when the dir was absent.
rm -rf "$TMP/migrations"
[ "$(run protect-applied-migrations.sh "$TMP/migrations/000001_init.up.sql")" = "0|" ] \
  || fail "protect-applied-migrations: missing migrations dir should allow (rc0, no stderr)"

# ---- protect-applied-migrations: dir present, existing migration file => BLOCKED ----
mkdir -p "$TMP/migrations"
: > "$TMP/migrations/000001_init.up.sql"
out="$(run protect-applied-migrations.sh "$TMP/migrations/000001_init.up.sql")"
[ "${out%%|*}" = "2" ] || fail "protect-applied-migrations: should BLOCK an existing migration file (got $out)"
echo "$out" | grep -q "BLOCKED" || fail "protect-applied-migrations: missing BLOCKED message"
# A `..` or `.` segment inside the missing part of a path fails closed: a later mkdir
# could make the path reach an existing migration.
for seg in .. .; do
  out="$(run protect-applied-migrations.sh "$TMP/migrations/not-yet/$seg/000001_init.up.sql")"
  [[ "${out%%|*}" = "2" ]] || fail "protect-applied-migrations: '$seg' in a missing suffix must fail closed (got $out)"
  echo "$out" | grep -q "Failed to resolve" || fail "protect-applied-migrations: '$seg' refusal message missing (got $out)"
  out="$(run protect-applied-migrations.sh "$TMP/migrations/not-yet/$seg")"
  [[ "${out%%|*}" = "2" ]] || fail "protect-applied-migrations: final '$seg' of a missing path must fail closed (got $out)"
done
# Spellings the editing tool resolves differently from the hook must not reach an
# existing migration: ~, surrounding blanks, a path relative to the session cwd, a
# newline that splits one path, and apply_patch markers the tool accepts.
pam() { # pam <json> ; echoes the hook's exit code
  local input=$1
  CLAUDE_PROJECT_DIR="$TMP" HOME="$(dirname "$TMP")" "$HOOK_BASH" "$HOOKS/protect-applied-migrations.sh" <<<"$input" >/dev/null 2>&1
  echo $?
}
# Write reaches the missing-suffix walk (an Edit with a missing parent already fails closed),
# so only Write runs guard the `.`/`..` checks there.
for seg in .. .; do
  for p in "$TMP/migrations/not-yet/$seg/000001_init.up.sql" "$TMP/migrations/not-yet/$seg"; do
    [[ "$(pam "$(jq -nc --arg p "$p" '{tool_name:"Write",tool_input:{file_path:$p}}')")" = "2" ]] \
      || fail "protect-applied-migrations: Write with '$seg' in a missing path must fail closed ($p)"
  done
done
mkdir -p "$TMP/sub"; : > "$TMP/sub/a.md"
MIG="$TMP/migrations/000001_init.up.sql"
# The Write runs are the real guard below; most Edit runs also fail closed on a missing parent.
for tool in Edit Write; do
  # shellcheck disable=SC2088 # the literal ~ is the input under test
  for p in "~/$(basename "$TMP")/migrations/000001_init.up.sql" " $MIG" "$MIG " "$TMP/migrations/"$'\n'"/../000001_init.up.sql" \
           $'\xc2\xa0'"$MIG" "$MIG"$'\xef\xbb\xbf' $'\xe3\x80\x80'"$MIG"; do
    [[ "$(pam "$(jq -nc --arg t "$tool" --arg p "$p" '{tool_name:$t,tool_input:{file_path:$p}}')")" = "2" ]] \
      || fail "protect-applied-migrations: $tool of a respelled migration path must fail closed ($(printf %q "$p"))"
  done
  [[ "$(pam "$(jq -nc --arg t "$tool" --arg c "$TMP/sub" '{tool_name:$t,cwd:$c,tool_input:{file_path:"../migrations/000001_init.up.sql"}}')")" = "2" ]] \
    || fail "protect-applied-migrations: $tool of a cwd-relative migration path must be blocked"
  # A relative path with the session cwd gone fails closed and names the cwd.
  err=$(CLAUDE_PROJECT_DIR="$TMP" "$HOOK_BASH" "$HOOKS/protect-applied-migrations.sh" 2>&1 >/dev/null \
    <<<"$(jq -nc --arg t "$tool" --arg c "$TMP/gone" '{tool_name:$t,cwd:$c,tool_input:{file_path:"docs/a.md"}}')"; echo "rc=$?")
  [[ "$err" == *"Session cwd '$TMP/gone'"*"rc=2" ]] \
    || fail "protect-applied-migrations: $tool of a relative path with a gone cwd must fail closed naming the cwd (got $err)"
done
for hdr in $'\v'"*** Update File: $MIG" "*** Add File: $MIG" " *** Update File: $MIG" "*** update file: $MIG" "*** Update File: $MIG"$'\r'; do
  [[ "$(pam "$(jq -nc --arg c "*** Begin Patch"$'\n'"$hdr"$'\n'"+x"$'\n'"*** End Patch" '{tool_name:"apply_patch",tool_input:{command:$c}}')")" = "2" ]] \
    || fail "protect-applied-migrations: apply_patch header must be caught ($(printf %q "$hdr"))"
done
# Legitimate creates still pass: a new migration, a new file in new nested dirs, an
# absolute path while the session cwd is gone, and apply_patch Move to into a new dir.
[[ "$(pam "$(jq -nc --arg p "$TMP/docs/abs.md" --arg c "$TMP/gone" '{tool_name:"Write",cwd:$c,tool_input:{file_path:$p}}')")" = "0" ]] \
  || fail "protect-applied-migrations: absolute Write must not need the session cwd"
[[ "$(pam "$(jq -nc --arg c "*** Begin Patch"$'\n'"*** Update File: $TMP/sub/a.md"$'\n'"*** Move to: $TMP/newdir/b.md"$'\n'"*** End Patch" '{tool_name:"apply_patch",tool_input:{command:$c}}')")" = "0" ]] \
  || fail "protect-applied-migrations: apply_patch Move to into a new directory must be allowed"
[[ "$(pam "$(jq -nc --arg p "$TMP/migrations/000002_next.up.sql" '{tool_name:"Write",tool_input:{file_path:$p}}')")" = "0" ]] \
  || fail "protect-applied-migrations: Write of a new migration must be allowed"
[[ "$(pam "$(jq -nc --arg p "$TMP/docs/new/a.md" '{tool_name:"Write",tool_input:{file_path:$p}}')")" = "0" ]] \
  || fail "protect-applied-migrations: Write into new nested directories must be allowed"
rm -rf "$TMP/migrations"

# ---- I1: invalid regex in protected_patterns fails CLOSED ----
cat > "$TMP/.claude/repo-config.json" <<'JSON'
{ "hooks": { "protected_patterns": ["[unbalanced"] } }
JSON
out="$(run protect-sensitive.sh "$TMP/src/whatever.go")"; [ "${out%%|*}" = "2" ] || fail "protect: invalid regex must fail closed (got $out)"
echo "$out" | grep -q "invalid regex" || fail "protect: invalid-regex message missing"

# ---- Marker-bypass engine (requires a git repo + branch; markers live under $HOME) ----
GTMP="$(mktemp -d)"; HT="$(mktemp -d)"
( cd "$GTMP" || exit 1
  export HOME="$HT" CLAUDE_PROJECT_DIR="$GTMP"
  ENTRY="services/auth/login.go"   # the protected file every marker case lists
  git init -q
  git checkout -q -b feature/test 2>/dev/null || git switch -q -c feature/test 2>/dev/null || true
  mkdir -p .claude
  cat > .claude/repo-config.json <<'JSON'
{ "hooks": { "protected_patterns": ["/auth/"] } }
JSON
  psrc() { rc=0; "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" <<<"$(fp_json "$GTMP/$ENTRY")" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
  # The documented format: $HOME/.claude/hook-bypass/<repo-key>/<branch, "/" as "__">.txt, where
  # repo-key is the canonical root without its leading "/", "_" as "_u", space as "_w", "/" as "__".
  real=$(pwd -P); key="${real#/}"; key="${key//_/_u}"; key="${key// /_w}"; key="${key//\//__}"
  MARKER=$("$HOOK_BASH" "$HOOKS/protect-sensitive.sh" --marker-path) || exit 42
  [[ "$MARKER" == "$HT/.claude/hook-bypass/$key/feature__test.txt" ]] || exit 42
  # (a) Without a marker, a protected file is BLOCKED -- also through the Claude-metadata
  #     exemption, which a ".." can leave (.claude/skills/../../services/...).
  [[ "$(psrc)" == 2 ]] || exit 31
  rc=0; "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" <<<"$(fp_json "$GTMP/.claude/skills/../../$ENTRY")" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == 2 ]] || exit 31
  mkdir -p .claude/skills && ln -s ../../services .claude/skills/svc || exit 99
  rc=0; "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" <<<"$(fp_json "$GTMP/.claude/skills/svc/${ENTRY#services/}")" >/dev/null 2>&1 || rc=$?
  rm -f .claude/skills/svc
  [[ "$rc" == 2 ]] || exit 31
  rc=0; "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" <<<"$(fp_json "$GTMP/.claude/skills/auth/SKILL.md")" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == 0 ]] || exit 31
  # (b) A home marker entry (repo-relative path) ALLOWS the file, and the log names the marker.
  mkdir -p "$(dirname "$MARKER")" && echo "$ENTRY" > "$MARKER"
  err="$("$HOOK_BASH" "$HOOKS/protect-sensitive.sh" <<<"$(fp_json "$GTMP/$ENTRY")" 2>&1 >/dev/null)"; rc=$?
  [[ "$rc" == 0 ]] || exit 32
  [[ "$err" == *"$MARKER"* ]] || exit 35
  # (c) A symlinked marker file is ignored.
  mv "$MARKER" "$HT/real.txt" && ln -s "$HT/real.txt" "$MARKER"
  [[ "$(psrc)" == 2 ]] || exit 33
  # (d) A '..' traversal entry is rejected.
  rm -f "$MARKER"; echo "../../../etc/passwd" > "$MARKER"
  [[ "$(psrc)" == 2 ]] || exit 34
  # (e) A symlink anywhere from ~/.claude down is refused: here the hook-bypass folder.
  echo "$ENTRY" > "$MARKER"
  mv "$HT/.claude/hook-bypass" "$HT/elsewhere" && ln -s "$HT/elsewhere" "$HT/.claude/hook-bypass"
  [[ "$(psrc)" == 2 ]] || exit 36
  rm "$HT/.claude/hook-bypass" && mv "$HT/elsewhere" "$HT/.claude/hook-bypass"
  [[ "$(psrc)" == 0 ]] || exit 32
  # (f) A marker for another repo-key, or for another branch, allows nothing.
  mv "$MARKER" "$(dirname "$MARKER")/feature__other.txt"
  [[ "$(psrc)" == 2 ]] || exit 37
  mkdir -p "$HT/.claude/hook-bypass/other__repo" && echo "$ENTRY" > "$HT/.claude/hook-bypass/other__repo/feature__test.txt"
  [[ "$(psrc)" == 2 ]] || exit 37
  # (g) Markers inside the repository allow nothing, whether untracked, committed, reached
  #     through a symlinked folder, or named in another letter case.
  mkdir -p .claude/state/hook-bypass decoy
  echo "$ENTRY" > .claude/state/hook-bypass/feature__test.txt
  [[ "$(psrc)" == 2 ]] || exit 38
  git add -f .claude/state/hook-bypass/feature__test.txt || exit 99
  [[ "$(psrc)" == 2 ]] || exit 38
  echo "$ENTRY" > .claude/state/hook-bypass/Feature__test.txt && git add -f .claude/state/hook-bypass/Feature__test.txt || exit 99
  [[ "$(psrc)" == 2 ]] || exit 38
  echo "$ENTRY" > decoy/feature__test.txt && git add -f decoy || exit 99
  mv .claude/state/hook-bypass .claude/state/old && ln -s ../../decoy .claude/state/hook-bypass || exit 99
  [[ "$(psrc)" == 2 ]] || exit 38
  # (i) Keys are one-to-one: roots and branches that a lossy "/"-to-"__" encoding would merge
  #     get different keys.
  mkdir -p "$HT/k/p/q__r" "$HT/k/p__q/r"
  k1=$("$HOOK_BASH" "$HOOKS/protect-sensitive.sh" --marker-path "$HT/k/p/q__r") || exit 44
  k2=$("$HOOK_BASH" "$HOOKS/protect-sensitive.sh" --marker-path "$HT/k/p__q/r") || exit 44
  [[ "$k1" != "$k2" ]] || exit 44
  bkeys=""
  for b in feature__test a_/b a/_b; do
    git symbolic-ref HEAD "refs/heads/$b" || exit 99
    bkeys+="$("$HOOK_BASH" "$HOOKS/protect-sensitive.sh" --marker-path)"$'\n' || exit 44
  done
  git symbolic-ref HEAD refs/heads/feature/test || exit 99
  [[ "$(printf '%s' "$bkeys" | sort -u | grep -c .)" == 3 && "$bkeys" != *"$MARKER"* ]] || exit 44
  # (k) Only exact on-disk names count. A case-insensitive filesystem opens a folder or file
  #     spelled in another case as the marker; either spelling authorizes nothing.
  mkdir -p "$(dirname "$MARKER")"
  echo "$ENTRY" > "${MARKER%/*}/Feature__test.txt"
  [[ "$(psrc)" == 2 ]] || exit 46
  rm -f "${MARKER%/*}/Feature__test.txt"
  mv "$HT/.claude/hook-bypass" "$HT/.claude/Hook-Bypass-tmp" && mv "$HT/.claude/Hook-Bypass-tmp" "$HT/.claude/Hook-Bypass" || exit 99
  echo "$ENTRY" > "$HT/.claude/Hook-Bypass/${MARKER#"$HT/.claude/hook-bypass/"}"
  [[ "$(psrc)" == 2 ]] || exit 46
  mv "$HT/.claude/Hook-Bypass" "$HT/.claude/Hook-Bypass-tmp" && mv "$HT/.claude/Hook-Bypass-tmp" "$HT/.claude/hook-bypass" || exit 99
  [[ "$(psrc)" == 0 ]] || exit 46
  # (j) The marker folder is protected even when the repository configures no patterns.
  printf '{}' > .claude/repo-config.json
  relm=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$HT/.claude/skills/../hook-bypass/k/b.txt" "$(pwd -P)") || exit 99
  for w in "$MARKER" "$HT/.claude/skills/../hook-bypass/k/b.txt" "$relm"; do
    rc=0; "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" <<<"$(fp_json "$w")" >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 2 ]] || exit 45
    rc=0; jq -cn --arg p "$w" '{tool_name:"Edit",tool_input:{file_path:$p,old_string:"a",new_string:"b"}}' \
      | "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 2 ]] || exit 45
  done
  rc=0; jq -cn --arg c 'echo x > ~/.claude/hook-bypass/k/feature__test.txt' "$BASH_INPUT" \
    | "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == 2 ]] || exit 45
  # Other spellings of the folder: letter case, "//", "..", and a symlink under /tmp, which
  # the scratch exemption would otherwise skip.
  mkdir -p "$HT/.claude/x"
  # Also: ".." after a symlink (the kernel climbs from the link's target), and a symlink as the
  # last component, pointing at a marker file.
  LNK=$(mktemp -d /tmp/marker-link.XXXXXX) && ln -s "$HT/.claude/hook-bypass" "$LNK/l" && ln -s "$HT/.claude/x" "$LNK/l2" \
    && mkdir -p "$HT/.claude/hook-bypass/k" && : > "$HT/.claude/hook-bypass/k/t.txt" && ln -s "$HT/.claude/hook-bypass/k/t.txt" "$LNK/f" || exit 99
  for w in "$HT/.Claude/Hook-Bypass/k/b.txt" "$HT/.claude//hook-bypass/k/b.txt" "$HT/.claude/x/../hook-bypass/k/b.txt" "$LNK/l/k/b.txt" \
           "$LNK/l2/../hook-bypass/k/b.txt" "$LNK/f"; do
    rc=0; "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" <<<"$(fp_json "$w")" >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 2 ]] || { rm -f "$LNK/l" "$LNK/l2" "$LNK/f"; rmdir "$LNK"; exit 45; }
    rc=0; jq -cn --arg c "echo x > $w" "$BASH_INPUT" \
      | "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 2 ]] || { rm -f "$LNK/l" "$LNK/l2" "$LNK/f"; rmdir "$LNK"; exit 45; }
  done
  # A relative operand from the session's directory, through a symlink.
  rc=0; jq -cn --arg c "echo x > l/k/b.txt" "$BASH_INPUT" \
    | (cd "$LNK" && "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" >/dev/null 2>&1) || rc=$?
  rm -f "$LNK/l" "$LNK/l2" "$LNK/f"; rmdir "$LNK"
  [[ "$rc" == 2 ]] || exit 45
  # A glob, and a symlink made earlier in the same command, name the folder only at run time.
  for c in 'echo x > ~/.claude/hook-by*/k/b.txt' 'echo x | tee ~/.claude/[h]ook-bypass/k/b.txt' \
           'echo x > ~/.claude/hook-$(echo bypass)/k/b.txt' 'echo x > ${X:-~/.claude/hook-bypass}/k/b.txt' 'echo x > ~/.claude/hook-$UNSET/k/b.txt' \
           'ln -s ~/.claude/hook-{bypass,} /tmp/mq' "echo x > ~/.claude/hook-by'p'ass/k/b.txt" \
           'echo x > ~/.claude/hook-by\pass/k/b.txt' 'cd ~/.claude && echo x > $(echo hook-by)pass/k/b.txt' \
           'echo x > $(echo ~/.claude)/hook-by$(echo p)ass/k/b.txt' \
           "echo hook-bypass; echo x > ~/.claude/hook-by'p'ass/k/b.txt" 'echo x > $(echo L2Fi | base64 -d)/k' \
           'f=$(printf %s ~/.cl; printf aude/h; printf ook-bypass); echo x > $f/k/b.txt' \
           'f="$(printf %s ~/.claude/hook-by; printf pass)"; echo x > $f/k/b.txt' \
           "echo x > \$'\\x7e/.claude/hook-bypass/k/b.txt'" 'echo x > $(mktemp -p ~/.claude/hook-bypass/k)' \
           'echo x > ${X:-$HOME/.claude/hook-by}pass/k' "f=\$'\\x7e/.claude/hook-bypass'; echo x > \$f/k" \
           'f=${HOME}$(printf /.claude/hook-by; printf pass); echo x > $f/k' \
           'f="x $(printf /.claude/hook-by; printf pass)"; echo x > ~$f/k' 'f=$(mktemp)/../../.claude/hook-$(echo by)pass; echo x > $f/k' \
           'f=~/.claude; f+=/hook-by; f+=pass; echo x > $f/k/b.txt' 'f[0]=$(printf ~/.claude/hook-by; printf pass); echo x > $f/k' \
           'f=$(mktemp -td); echo x > $f/k' \
           'ln -s ~/.claude/hook-bypass /tmp/ml && echo x > /tmp/ml/k/b.txt' \
           'ln -s ~/.claude /tmp/mc && echo x > /tmp/mc/hook-by*/k/b.txt'; do
    rc=0; jq -cn --arg c "$c" "$BASH_INPUT" \
      | "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 2 ]] || exit 45
  done
  for c in 'ln -s src/a.go /tmp/ml' 'echo x > src/*.go' 'echo x > src/{a,b}.go' 'echo x > out-$(date +%s).log' 'echo x > $(mktemp)' 'f=$(mktemp); echo x > "$f"' 'd=$(mktemp -d /tmp/t.XXXXXX); echo x > $d/a' 'echo x > ${HOME}/notes.txt' \
           'grep hook-bypass README.md > notes.txt' "echo x > 'out file.txt'"; do
    rc=0; jq -cn --arg c "$c" "$BASH_INPUT" \
      | "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 0 ]] || exit 45
  done
  rc=0; jq -cn --arg c "echo x > /tmp/plain-scratch.txt" "$BASH_INPUT" \
    | "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == 0 ]] || exit 45
  # Bounds. A value longer than the 4096-character scan is opaque however its quotes pad it,
  # options (--flag=value) are not assignments, and past 1000 assignments the command is
  # refused rather than left to a hook timeout, which fails open.
  pad=$(printf "''%.0s" $(seq 2100))
  for c in "f=$pad\$(printf ~/.claude/hook-by; printf pass); echo x > \$f/k" \
           "$(for i in $(seq 1001); do printf 'v%s=x; ' "$i"; done)echo ok"; do
    rc=0; jq -cn --arg c "$c" "$BASH_INPUT" | "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 2 ]] || exit 47
  done
  c="printf x $(for i in $(seq 300); do printf -- '--opt%s=y ' "$i"; done)> /tmp/opts.txt"
  rc=0; jq -cn --arg c "$c" "$BASH_INPUT" | "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == 0 ]] || exit 47
  # (h) The example config's tooling pattern stops an agent from writing a home marker.
  jq '{hooks:{protected_patterns:.hooks.protected_patterns}}' "$HERE/../config/repo-config.example.json" > .claude/repo-config.json || exit 99
  rc=0; "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" <<<"$(fp_json "$MARKER")" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == 2 ]] || exit 43
)
mrc=$?; rm -rf "$GTMP" "$HT"
case "$mrc" in
  0) ;;
  31) fail "marker: protected file should be BLOCKED without a marker" ;;
  32) fail "marker: a valid home marker entry should ALLOW the file" ;;
  33) fail "marker: symlinked marker must be ignored (file BLOCKED)" ;;
  34) fail "marker: '..' traversal entry must be rejected (file BLOCKED)" ;;
  35) fail "marker: ALLOWED bypass log must name the marker path" ;;
  36) fail "marker: a symlinked folder under ~/.claude must be refused (file BLOCKED)" ;;
  37) fail "marker: a marker for another repo or branch must allow nothing (file BLOCKED)" ;;
  38) fail "marker: a marker inside the repository must allow nothing (file BLOCKED)" ;;
  44) fail "marker: repo and branch keys must be one-to-one" ;;
  46) fail "marker: only exact on-disk folder and file names may authorize" ;;
  47) fail "marker: cut words are opaque, options are not assignments, and oversize commands are refused" ;;
  45) fail "marker: the marker folder must be protected, in every spelling, even with no configured patterns" ;;
  43) fail "marker: the example tooling pattern must block writing a home marker" ;;
  42) fail "marker: --marker-path must print \$HOME/.claude/hook-bypass/<repo-key>/<branch-key>.txt" ;;
  *) fail "marker: unexpected failure ($mrc)" ;;
esac

# ---- protect-sensitive: Bash writes are guarded too (follow-up 27) ----
cmdrun() { # cmdrun <hook> <command> ; echoes rc
  local hook="$1" cmd="$2" rc=0
  jq -cn --arg c "$cmd" "$BASH_INPUT" | CLAUDE_PROJECT_DIR="$TMP" "$HOOK_BASH" "$HOOKS/$hook" >/dev/null 2>&1 || rc=$?
  echo "$rc"
}
cat > "$TMP/.claude/repo-config.json" <<'JSON'
{ "hooks": { "protected_patterns": ["/auth/"] } }
JSON
[[ "$(cmdrun protect-sensitive.sh "sed -i s/a/b/ services/auth/login.go")" = "2" ]] || fail "protect: Bash sed -i on a protected file must BLOCK"
[[ "$(cmdrun protect-sensitive.sh "echo x > services/auth/login.go")" = "2" ]] || fail "protect: Bash redirect onto a protected file must BLOCK"
[[ "$(cmdrun protect-sensitive.sh "cat services/auth/login.go")" = "0" ]] || fail "protect: Bash read of a protected file should allow"

# ---- protect-env-files: only .env.example is exempt; Bash is covered (follow-ups 10, 29) ----
for f in .env .env.e2e .env.eu-production .env.local app/prod.env; do
  [[ "$(run protect-env-files.sh "$TMP/$f")" != "0|" ]] || fail "env: $f must BLOCK"
done
[[ "$(run protect-env-files.sh "$TMP/.env.example")" = "0|" ]] || fail "env: .env.example should allow"
[[ "$(cmdrun protect-env-files.sh "cat desktop/.env")" = "2" ]] || fail "env: Bash cat of .env must BLOCK"
[[ "$(cmdrun protect-env-files.sh "cat .env.example")" = "0" ]] || fail "env: Bash cat of .env.example should allow"
[[ "$(cmdrun protect-env-files.sh "git status")" = "0" ]] || fail "env: unrelated Bash should allow"
for c in "cat .env*" "cat .en?" "cat .en''v" "cat {.env,x}" "cat .ENV" 'cat ".env"*' "cat '.en'?"; do
  [[ "$(cmdrun protect-env-files.sh "$c")" = "2" ]] || fail "env: Bash $c must BLOCK"
done
[[ "$(cmdrun protect-env-files.sh "cat .*")" = "2" ]] || fail "env: Bash cat .* must BLOCK"
for c in 'grep -rn "process.env" src' "rg import.meta.env" "ls config.env" \
         "jq -r '.[] | .name' f.json" "sed 's/.*foo//' x" "gh api x --jq '.[0].id'" "echo '.env*'"; do
  [[ "$(cmdrun protect-env-files.sh "$c")" = "0" ]] || fail "env: Bash $c should allow"
done

# ---- protect-applied-migrations: Write may create, never overwrite (follow-up 8) ----
wrun() { local path="$1" rc=0; jq -cn --arg p "$path" '{tool_name:"Write",tool_input:{file_path:$p,content:"x"}}' | CLAUDE_PROJECT_DIR="$TMP" "$HOOK_BASH" "$HOOKS/protect-applied-migrations.sh" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
mkdir -p "$TMP/migrations"; : > "$TMP/migrations/000001_init.up.sql"
[[ "$(wrun "$TMP/migrations/000001_init.up.sql")" = "2" ]] || fail "migrations: Write over an existing migration must BLOCK"
[[ "$(wrun "$TMP/migrations/000002_next.up.sql")" = "0" ]] || fail "migrations: Write of a new migration should allow"

# ---- Default-branch trust: resolution order, and guards a pull request cannot weaken ----
DB="$TMP/default-branch"; mkdir -p "$DB/.claude" "$DB/db/migrations" "$DB/services/auth"
g() { git -C "$DB" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
cat > "$DB/.claude/repo-config.json" <<'JSON'
{ "hooks": { "protected_patterns": ["/auth/"] }, "migrations": { "dir": "db/migrations/" } }
JSON
: > "$DB/db/migrations/000001_init.up.sql"
{ g init -q && g add -f .claude/repo-config.json db/migrations && g commit -q --no-verify -m base; } \
  || fail "default branch: cannot build the git fixture"
dbref() { ( . "$HOOKS/default-branch-config.sh" && rc_default_ref "$DB" ); }
[[ -z "$(dbref)" ]] || fail "default branch: no remote-tracking ref must resolve to nothing"
g update-ref refs/remotes/origin/master HEAD
[[ "$(dbref)" == refs/remotes/origin/master ]] || fail "default branch: origin/master is the last fallback"
g update-ref refs/remotes/origin/main HEAD
[[ "$(dbref)" == refs/remotes/origin/main ]] || fail "default branch: origin/main comes before origin/master"
g update-ref refs/remotes/origin/trunk HEAD && g config init.defaultBranch trunk
[[ "$(dbref)" == refs/remotes/origin/trunk ]] || fail "default branch: init.defaultBranch comes before main"
g symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
[[ "$(dbref)" == refs/remotes/origin/main ]] || fail "default branch: origin/HEAD comes first"
( . "$HOOKS/default-branch-config.sh" && rc_default_config "$DB/services" >/dev/null ) \
  && fail "default branch: a subdirectory must not count as the trusted root"
# The working tree drops the pattern and repoints the migrations dir; the default branch still guards both.
echo '{ "hooks": { "protected_patterns": [] }, "migrations": { "dir": "elsewhere/" } }' > "$DB/.claude/repo-config.json"
rc=0; CLAUDE_PROJECT_DIR="$DB" "$HOOK_BASH" "$HOOKS/protect-sensitive.sh" <<<"$(fp_json "$DB/services/auth/login.go")" >/dev/null 2>&1 || rc=$?
[[ "$rc" = 2 ]] || fail "protect: a working-tree config must not remove a default-branch pattern (rc $rc)"
rc=0; CLAUDE_PROJECT_DIR="$DB" "$HOOK_BASH" "$HOOKS/protect-applied-migrations.sh" \
  <<<"$(jq -nc --arg p "$DB/db/migrations/000001_init.up.sql" '{tool_name:"Edit",tool_input:{file_path:$p}}')" >/dev/null 2>&1 || rc=$?
[[ "$rc" = 2 ]] || fail "migrations: a working-tree config must not unprotect the default branch's migrations dir (rc $rc)"

# Bot-PR review coverage: a review on an older SHA must never count.
bash "$HERE/../plugins/core-lifecycle/skills/enhanced-pr-review/test-review-coverage.sh" \
  || fail "review-coverage regression failed"

echo "ALL PASS"
