#!/usr/bin/env bash
# Test harness for install.sh — claude path + doctor.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
# shellcheck disable=SC2016 # $path is a jq variable, not a shell expansion
readonly SH_QUOTE_FILTER='$path | @sh'

# No args -> usage message on stderr, exit 2.
set +e
out="$("$HERE/install.sh" 2>&1)"; rc=$?
set -e
[[ "$rc" = 2 ]] || fail "no-args should exit 2, got $rc"
printf '%s\n' "$out" | grep -q "^usage:" || fail "no-args should print a usage line"

# --user is only meaningful for the claude subcommand (it targets $HOME/.claude); none of the
# rulesync-compiled platforms have a user-scope target, so --user there must fail fast rather
# than silently install somewhere nothing reads from.
set +e
out="$("$HERE/install.sh" codex --user 2>&1)"; rc=$?
set -e
[[ "$rc" = 2 ]] || fail "codex --user should exit 2, got $rc"
printf '%s\n' "$out" | grep -qF -- "--user is only supported for the claude subcommand" || \
  fail "codex --user did not print the expected fail-fast message"

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
git -C "$tmp" init -q

# Verify both compiler invocations without downloading or executing an npm
# package. npm flags must precede the package so they are interpreted by npx.
mkdir -p "$tmp/fake-bin" "$tmp/offline-target"
cat > "$tmp/fake-bin/npx" <<'SH'
#!/usr/bin/env bash
set -eu
[ "${1:-}" = --ignore-scripts ] && [ "${2:-}" = -y ] && [ "${3:-}" = rulesync@16.7.0 ] || exit 9
printf '%s\n' "${4:-}" >> "$RULESYNC_TRACE"
SH
chmod +x "$tmp/fake-bin/npx"
RULESYNC_TRACE="$tmp/rulesync-trace" PATH="$tmp/fake-bin:$PATH" \
  "$HERE/install.sh" codex --project "$tmp/offline-target" >/dev/null
[[ "$(cat "$tmp/rulesync-trace")" = "$(printf 'import\ngenerate')" ]] || fail "rulesync lifecycle policy not applied to both calls"

"$HERE/install.sh" claude --project "$tmp"

[[ -f "$tmp/scripts/repo-config.sh" ]] || fail "repo-config.sh not installed"
[[ -f "$tmp/.claude/repo-config.reference.md" ]] || fail "repo-config.reference.md not installed"
[[ -f "$tmp/.claude/repo-config.example.json" ]] || fail "repo-config.example.json not installed"
[[ -d "$tmp/.claude/skills/dev-lifecycle" ]] || fail "skills not installed"
[[ -d "$tmp/.claude/agents" ]] || fail "agents not installed"
jq -e '.hooks | length > 0' "$tmp/.claude/settings.json" >/dev/null || fail "hooks not wired"
# The bypass-marker folder is guarded by settings, not by hook parsing: an Edit deny rule for
# the file tools. Both shipped files carry it, and so does a fresh install. No sandbox settings
# ship: the sandbox rollout was abandoned.
MARKER_GUARD='(.permissions.deny | index("Edit(~/.claude/hook-bypass/**)") != null) and (has("sandbox") | not)'
for f in "$HERE/config/base.settings.json" "$HERE/config/consumer-settings.example.json" "$tmp/.claude/settings.json"; do
  jq -e "$MARKER_GUARD" "$f" >/dev/null || fail "marker-folder deny rule missing or sandbox settings shipped: $f"
done
# Claude Code matches no call against a Write(path), NotebookEdit(path) or MultiEdit(path) rule;
# Edit(path) governs every file-writing tool. A shipped rule in that form protects nothing.
DEAD_RULES='[.permissions // {} | .[]? | arrays | .[] | strings | select(test("^(Write|NotebookEdit|MultiEdit)\\("))] | length == 0'
for f in "$HERE/config/base.settings.json" "$HERE/config/consumer-settings.example.json" "$tmp/.claude/settings.json"; do
  jq -e "$DEAD_RULES" "$f" >/dev/null || fail "dead Write(...)-style permission rule in $f; use Edit(...)"
done
[[ ! -d "$tmp/.claude/skills/supervise" ]] || fail "fleet installed without --with-fleet"
[[ -f "$tmp/.claude/skills/verify-quality-gate/SKILL.md" ]] || fail "verify-quality-gate skill not installed"

# Upstream updates reach files the adopter never touched; hand-edited ones are kept.
up="$tmp/upstream"; mkdir -p "$up"; cp -R "$HERE/install.sh" "$HERE/plugins" "$HERE/config" "$HERE/scripts" "$HERE/docs" "$up/"
proj="$tmp/locked"; git -C "$tmp" init -q "$proj" 2>/dev/null || git init -q "$proj"
"$up/install.sh" claude --project "$proj" >/dev/null
[[ -f "$proj/.claude/.agentic-dev-tooling.lock" ]] || fail "install did not write its lock"
echo "UPSTREAM-v2" >> "$up/plugins/core-lifecycle/skills/ci-status/SKILL.md"
"$up/install.sh" claude --project "$proj" >/dev/null
grep -q UPSTREAM-v2 "$proj/.claude/skills/ci-status/SKILL.md" || fail "upstream update did not reach an untouched install"
echo "LOCAL-EDIT" >> "$proj/.claude/skills/ci-status/SKILL.md"
echo "UPSTREAM-v3" >> "$up/plugins/core-lifecycle/skills/ci-status/SKILL.md"
"$up/install.sh" claude --project "$proj" >/dev/null
grep -q LOCAL-EDIT "$proj/.claude/skills/ci-status/SKILL.md" || fail "hand-edited install was overwritten"
if grep -q UPSTREAM-v3 "$proj/.claude/skills/ci-status/SKILL.md"; then fail "hand-edited install took the upstream change"; fi
# An explicitly owned Internal/local path must survive even a force install.
# A protected nested path also protects its containing skill directory.
jq -n '{paths:[".claude/skills/ci-status/SKILL.md", ".claude/settings.json"]}' > "$proj/.claude/agentic-protected-paths.json"
settings_before="$(cat "$proj/.claude/settings.json")"
"$up/install.sh" claude --project "$proj" --force >/dev/null
grep -q LOCAL-EDIT "$proj/.claude/skills/ci-status/SKILL.md" || fail "force replaced a protected customization"
[[ "$(cat "$proj/.claude/settings.json")" = "$settings_before" ]] || fail "force changed protected settings"
bad_protection="$tmp/bad-protection"; mkdir -p "$bad_protection/.claude"
printf '{"paths":["../outside"]}\n' > "$bad_protection/.claude/agentic-protected-paths.json"
if "$up/install.sh" claude --project "$bad_protection" >/dev/null 2>&1; then fail "invalid protected path accepted"; fi
[[ ! -d "$bad_protection/.claude/skills" ]] || fail "invalid protection mutated destination"
printf '{"paths":[".claude\\\\skills"]}\n' > "$bad_protection/.claude/agentic-protected-paths.json"
if "$up/install.sh" claude --project "$bad_protection" >/dev/null 2>&1; then fail "single-backslash protected path accepted"; fi
printf '{"paths":[]}\n' > "$tmp/protect-target.json"; rm "$bad_protection/.claude/agentic-protected-paths.json"
ln -s "$tmp/protect-target.json" "$bad_protection/.claude/agentic-protected-paths.json"
if "$up/install.sh" claude --project "$bad_protection" >/dev/null 2>&1; then fail "symlinked protected paths accepted"; fi
rm "$bad_protection/.claude/agentic-protected-paths.json"; mkdir "$bad_protection/.claude/agentic-protected-paths.json"
if "$up/install.sh" claude --project "$bad_protection" >/dev/null 2>&1; then fail "directory protected paths accepted"; fi
rmdir "$bad_protection/.claude/agentic-protected-paths.json"
[[ ! -d "$bad_protection/.claude/skills" ]] || fail "refused protection mutated destination"
rm "$proj/.claude/agentic-protected-paths.json"
# A symlink the adopter added is a local change too, so the next update must not delete it.
ln -s SKILL.md "$proj/.claude/skills/pr-creation/local-notes"
echo "UPSTREAM-v2" >> "$up/plugins/core-lifecycle/skills/pr-creation/SKILL.md"
"$up/install.sh" claude --project "$proj" >/dev/null
[[ -L "$proj/.claude/skills/pr-creation/local-notes" ]] || fail "upstream update deleted an adopter-added symlink"

# I9: the path-scoped rules docs must land at .claude/rules/<name>.md -- that is the path
# skills and agents cite ("see .claude/rules/labels.md"), so a missing install makes every
# one of those references dangle.
[[ -d "$tmp/.claude/rules" ]] || fail "docs/rules not installed to .claude/rules/"
for r in "$HERE/docs/rules"/*.md; do
  [[ -f "$tmp/.claude/rules/$(basename "$r")" ]] || fail "rules doc not installed: $(basename "$r")"
done

# I5: both previously-orphaned hooks must be wired, not just shipped as files. They existed
# in plugins/guardrails/hooks/ but no settings entry ever invoked them.
# --project hook commands are anchored at the session root, never bare relative: hooks run in
# Claude's CURRENT directory, which follows it into worktrees (see install.sh).
P='"${CLAUDE_PROJECT_DIR:-.}"/.claude/hooks/'
# Every hook command in a settings.json, one per line.
HOOK_CMDS='[.hooks[][].hooks[].command] | .[]'
wired="$(jq -r "$HOOK_CMDS" "$tmp/.claude/settings.json")"
printf '%s\n' "$wired" | grep -qxF "${P}issue-creation-nudge.sh" \
  || fail "issue-creation-nudge.sh is installed but not wired (UserPromptSubmit)"
printf '%s\n' "$wired" | grep -qxF "${P}protect-applied-migrations.sh" \
  || fail "protect-applied-migrations.sh is installed but not wired (PreToolUse Edit)"
jq -e --arg c "${P}issue-creation-nudge.sh" '[.hooks.UserPromptSubmit[].hooks[].command] | index($c) != null' \
  "$tmp/.claude/settings.json" >/dev/null || fail "issue-creation-nudge.sh wired to the wrong event"
jq -e --arg c "${P}protect-applied-migrations.sh" '[.hooks.PreToolUse[] | select(.matcher | test("Edit")) | .hooks[].command] | index($c) != null' \
  "$tmp/.claude/settings.json" >/dev/null || fail "protect-applied-migrations.sh wired without an Edit matcher"

# I6a: the marketplace route registers hooks from each plugin's own hooks/hooks.json, not
# from settings.json. Every command there must name a script that ships in the same plugin.
for pj in "$HERE/plugins"/*/hooks/hooks.json; do
  [[ -e "$pj" ]] || continue
  jq -e '.hooks | length > 0' "$pj" >/dev/null || fail "$pj declares no hook events"
  while IFS= read -r cmd; do
    script="${cmd##*/}"; script="${script%\"}"
    [[ -f "$(dirname "$pj")/$script" ]] || fail "$pj references a missing script: $script"
  done < <(jq -r "$HOOK_CMDS" "$pj")
done

# Skill hygiene: scaffold-* dirs hold only SKILL.md.template (no real SKILL.md) and must be
# skipped by the installer. _shared has no SKILL.md either but IS a real dependency (several
# skills reference it via relative links, e.g. dev-lifecycle -> ../_shared/dispatchable-skills.md)
# so it must still be installed.
[[ ! -d "$tmp/.claude/skills/scaffold-component" ]] || fail "scaffold-component (template-only) should not be installed"
[[ ! -d "$tmp/.claude/skills/scaffold-endpoint" ]] || fail "scaffold-endpoint (template-only) should not be installed"
[[ -d "$tmp/.claude/skills/_shared" ]] || fail "_shared (real skill dependency, no SKILL.md) should still be installed"
[[ -f "$tmp/.claude/skills/_shared/dispatchable-skills.md" ]] || fail "_shared contents missing"

# Wired hook commands must resolve to a script that actually exists at the installed location
# (root/.claude/hooks/<name>.sh) -- not a stale $CLAUDE_PROJECT_DIR/hooks/... path.
hookcmds="$(jq -r "$HOOK_CMDS" "$tmp/.claude/settings.json")"
printf '%s\n' "$hookcmds" | grep -q 'CLAUDE_PROJECT_DIR/hooks/' && fail "hook command still points at an unadapted \$CLAUDE_PROJECT_DIR/hooks/ path"
while IFS= read -r cmd; do
  case "$cmd" in
    "$P"*)
      script="${cmd#"$P"}"
      [[ -f "$tmp/.claude/hooks/$script" ]] || fail "wired hook command has no installed script: $cmd"
      ;;
    .claude/hooks/*) fail "--project left a bare relative hook command (resolves against Claude's cwd, not the root): $cmd" ;;
    *) fail "unexpected hook command shape: $cmd" ;;
  esac
done <<EOF
$hookcmds
EOF

hooks_before="$(jq -c '.hooks' "$tmp/.claude/settings.json")"
pretooluse_before="$(jq '.hooks.PreToolUse | length' "$tmp/.claude/settings.json")"
guard_before="$(jq -c '{permissions, sandbox}' "$tmp/.claude/settings.json")"

# Idempotency: re-running claude install must not error and must not duplicate hook entries.
"$HERE/install.sh" claude --project "$tmp"

hooks_after="$(jq -c '.hooks' "$tmp/.claude/settings.json")"
pretooluse_after="$(jq '.hooks.PreToolUse | length' "$tmp/.claude/settings.json")"
[[ "$hooks_before" = "$hooks_after" ]] || fail "re-running install.sh claude changed hook wiring"
[[ "$pretooluse_before" = "$pretooluse_after" ]] || fail "re-running install.sh claude duplicated PreToolUse hook entries ($pretooluse_before -> $pretooluse_after)"
[[ "$guard_before" == "$(jq -c '{permissions, sandbox}' "$tmp/.claude/settings.json")" ]] \
  || fail "re-running install.sh claude changed permissions or sandbox"

# permissions are unioned into an existing project's settings: every project entry is kept and
# missing base entries are added once. The project's own sandbox settings stay untouched.
for enabled in false true; do
  merge_target="$tmp/merge-$enabled"; mkdir -p "$merge_target/.claude"
  jq -n --argjson e "$enabled" '{permissions: {allow: ["Bash(ls)"], deny: ["Bash(curl *)", "Edit(~/.claude/hook-bypass/**)"]},
    sandbox: {enabled: $e, excludedCommands: ["docker"], filesystem: {denyWrite: ["~/secret"]}}}' > "$merge_target/.claude/settings.json"
  "$HERE/install.sh" claude --project "$merge_target" >/dev/null || fail "install into a project with permissions and sandbox failed"
  jq -e --argjson e "$enabled" --slurpfile base "$HERE/config/base.settings.json" '
    .permissions.allow == ["Bash(ls)"]
    and (.permissions.deny | index("Bash(curl *)") == 0)
    and ([.permissions.deny[] | select(. == "Edit(~/.claude/hook-bypass/**)")] | length == 1)
    and ($base[0].permissions.deny - .permissions.deny == [])
    and .sandbox == {enabled: $e, excludedCommands: ["docker"], filesystem: {denyWrite: ["~/secret"]}}' \
    "$merge_target/.claude/settings.json" >/dev/null || fail "permissions/sandbox merge (sandbox.enabled=$enabled): $(jq -c '{permissions, sandbox}' "$merge_target/.claude/settings.json")"
done

# copy() must never run `cp -R` against an existing destination directory (GNU/coreutils cp
# nests the source inside it there, unlike BSD cp with a trailing-slash source -- reproduced on
# coreutils 9.11). After two installs onto the same target, dev-lifecycle must not contain a
# nested copy of itself, and its SKILL.md must still be directly at depth 1.
nested="$(find "$tmp/.claude/skills/dev-lifecycle" -mindepth 1 -maxdepth 1 -name dev-lifecycle)"
[[ -z "$nested" ]] || fail "copy() nested dev-lifecycle into itself: $nested"
[[ -f "$tmp/.claude/skills/dev-lifecycle/SKILL.md" ]] || fail "SKILL.md missing at depth 1 after re-run (nested copy?)"

doctor_out="$("$HERE/install.sh" doctor)" || fail "doctor errored"
printf '%s\n' "$doctor_out" | grep -q "^ok: git" || fail "doctor did not report git as ok"
printf '%s\n' "$doctor_out" | grep -q "^ok: jq" || fail "doctor did not report jq as ok"
printf '%s\n' "$doctor_out" | grep -qE "^(ok|warn): gh" || fail "doctor did not report gh ok/warn"

# CRITICAL 1 regression: jq's `*` deep-merge replaces (doesn't union) array-valued keys, so a
# naive merge would silently drop every adopter-authored hook the moment they had ANY existing
# hooks.PreToolUse entry. Pre-seed a target with one custom hook and confirm install unions
# rather than clobbers: both the custom hook and destructive-commands.sh must survive.
custom_target="$tmp/custom-hooks-target"
mkdir -p "$custom_target/.claude"; git -C "$custom_target" init -q
cat > "$custom_target/.claude/settings.json" <<'JSON'
{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"my-custom-hook.sh"}]}]}}
JSON
"$HERE/install.sh" claude --project "$custom_target" >/dev/null
merged_cmds="$(jq -r '[.hooks.PreToolUse[].hooks[].command] | .[]' "$custom_target/.claude/settings.json")"
printf '%s\n' "$merged_cmds" | grep -qx "my-custom-hook.sh" || fail "adopter's pre-existing custom hook was dropped by the merge"
printf '%s\n' "$merged_cmds" | grep -qxF "${P}destructive-commands.sh" || fail "base guardrail hook was dropped by the merge"

# Regression: an install written before hook paths were anchored has bare relative commands,
# including one behind an interpreter. Seen live: a session that started at an org root and moved
# into a repo worktree ran that repo's protect-env-files.sh for Bash calls, and failed every Read
# on `python3 .claude/hooks/copilot-read-deny.py`, which the repo did not have. A re-install must
# anchor both, without duplicating the base hook it already had.
legacy="$tmp/legacy-relative-target"
mkdir -p "$legacy/.claude"; git -C "$legacy" init -q
cat > "$legacy/.claude/settings.json" <<'JSON'
{"hooks":{"PreToolUse":[
  {"matcher":"Read|Grep|Edit|Write|Bash","hooks":[{"type":"command","command":".claude/hooks/protect-env-files.sh"}]},
  {"matcher":"Read","hooks":[{"type":"command","command":"python3 .claude/hooks/copilot-read-deny.py"}]}]}}
JSON
"$HERE/install.sh" claude --project "$legacy" >/dev/null
legacy_cmds="$(jq -r "$HOOK_CMDS" "$legacy/.claude/settings.json")"
printf '%s\n' "$legacy_cmds" | grep -qxF "python3 ${P}copilot-read-deny.py" \
  || fail "re-install did not anchor an interpreter-prefixed relative hook command"
[[ "$(printf '%s\n' "$legacy_cmds" | grep -cF 'protect-env-files.sh')" == 1 ]] \
  || fail "re-install duplicated protect-env-files.sh instead of anchoring the existing entry"
printf '%s\n' "$legacy_cmds" | grep -qE '^(python3 )?\.claude/hooks/' \
  && fail "re-install left a bare relative hook command"

# Regression: adopters who already wrote ${CLAUDE_PROJECT_DIR} commands, in any balanced shape,
# must come out anchored, parseable and deduped against the base hook. An earlier norm matched
# each quote on its own, so a whole-path-quoted command kept its closing quote, no shell could
# parse it, and a blocking hook that cannot parse blocks every call. An unbalanced form must be
# left exactly as written, never passed off as the base hook.
shapes="$tmp/project-dir-shapes-target"
mkdir -p "$shapes/.claude"; git -C "$shapes" init -q
cat > "$shapes/.claude/settings.json" <<'JSON'
{"hooks":{"PreToolUse":[
  {"matcher":"Bash","hooks":[{"type":"command","command":"\"$CLAUDE_PROJECT_DIR/.claude/hooks/destructive-commands.sh\""}]},
  {"matcher":"Read|Grep|Edit|Write|Bash","hooks":[{"type":"command","command":"\"${CLAUDE_PROJECT_DIR}\"/.claude/hooks/protect-env-files.sh"}]},
  {"matcher":"Edit|Write|Bash","hooks":[{"type":"command","command":"$CLAUDE_PROJECT_DIR/.claude/hooks/protect-sensitive.sh"}]},
  {"matcher":"Edit|Write","hooks":[{"type":"command","command":"${CLAUDE_PROJECT_DIR}/.claude/hooks/protect-applied-migrations.sh"}]},
  {"matcher":"Read","hooks":[{"type":"command","command":"python3 \"${CLAUDE_PROJECT_DIR}/.claude/hooks/my-read.py\""}]},
  {"matcher":"Read","hooks":[{"type":"command","command":"python3 \"${CLAUDE_PROJECT_DIR}/.claude/hooks/my-read(legacy).py\""}]},
  {"matcher":"Read","hooks":[{"type":"command","command":"${CLAUDE_PROJECT_DIR/.claude/hooks/my-broken.sh"}]}]}}
JSON
custom_absolute_arg="echo $shapes/.claude/hooks/my-absolute.sh"
jq --arg cmd "$shapes/.claude/hooks/my-absolute.sh" --arg custom "$custom_absolute_arg" '
    .hooks.PreToolUse += [
      {matcher:"Read", hooks:[{type:"command", command:$cmd}]},
      {matcher:"Read", hooks:[{type:"command", command:$custom}]}
    ]' \
  "$shapes/.claude/settings.json" > "$shapes/.claude/local-settings.json"
mv "$shapes/.claude/local-settings.json" "$shapes/.claude/settings.json"
"$HERE/install.sh" claude --project "$shapes" >/dev/null
shape_cmds="$(jq -r "$HOOK_CMDS" "$shapes/.claude/settings.json")"
for h in destructive-commands.sh protect-env-files.sh protect-sensitive.sh protect-applied-migrations.sh; do
  [[ "$(printf '%s\n' "$shape_cmds" | grep -cF "$h")" == 1 ]] || fail "project-dir shape for $h was duplicated or dropped"
  printf '%s\n' "$shape_cmds" | grep -qxF "${P}$h" || fail "project-dir shape for $h was not anchored to the canonical form"
done
printf '%s\n' "$shape_cmds" | grep -qxF 'python3 "${CLAUDE_PROJECT_DIR}/.claude/hooks/my-read.py"' \
  || fail "already anchored custom command was rewritten"
printf '%s\n' "$shape_cmds" | grep -qxF 'python3 "${CLAUDE_PROJECT_DIR}/.claude/hooks/my-read(legacy).py"' \
  || fail "whole-path quoting was lost for a hook path containing parentheses"
printf '%s\n' "$shape_cmds" | grep -qxF "${P}my-absolute.sh" \
  || fail "a legacy absolute project hook was not re-anchored"
printf '%s\n' "$shape_cmds" | grep -qxF "$custom_absolute_arg" \
  || fail "project install rewrote an absolute argument to a custom command"
printf '%s\n' "$shape_cmds" | grep -qxF '${CLAUDE_PROJECT_DIR/.claude/hooks/my-broken.sh' \
  || fail "an unbalanced project-dir form was rewritten instead of left as written"
while IFS= read -r cmd; do
  [[ "$cmd" == *my-broken.sh ]] && continue
  bash -n -c "$cmd" 2>/dev/null || fail "re-install produced a hook command no shell can parse: $cmd"
done <<EOF
$shape_cmds
EOF

# drift-check must not count a hook whose path cannot expand as present.
drift_ok="$tmp/drift-ok.json"; drift_bad="$tmp/drift-bad.json"; drift_quoted="$tmp/drift-quoted.json"
cp "$tmp/.claude/settings.json" "$drift_ok"
jq --arg quoted '"${CLAUDE_PROJECT_DIR}/.claude/hooks/destructive-commands.sh"' \
  '(.hooks.PreToolUse[].hooks[] | select(.command | endswith("destructive-commands.sh")) | .command) = $quoted' \
  "$drift_ok" > "$drift_quoted"
jq --arg bad '${CLAUDE_PROJECT_DIR/.claude/hooks/destructive-commands.sh' \
  '(.hooks.PreToolUse[].hooks[] | select(.command | endswith("destructive-commands.sh")) | .command) |= $bad' \
  "$drift_ok" > "$drift_bad"
"$HERE/scripts/drift-check.sh" "$HERE/config/base.settings.json" "$drift_ok" >/dev/null \
  || fail "drift-check reported drift on a freshly installed settings.json"
"$HERE/scripts/drift-check.sh" "$HERE/config/base.settings.json" "$drift_quoted" >/dev/null \
  || fail "drift-check did not recognize a whole-quoted managed command"
"$HERE/scripts/drift-check.sh" "$HERE/config/base.settings.json" "$drift_bad" >/dev/null \
  && fail "drift-check accepted an unbalanced \${CLAUDE_PROJECT_DIR/... hook as the base hook"

# IMPORTANT 3: --user scope hook commands must be absolute, not the relative ".claude/hooks/..."
# form used for --project -- a relative command in ~/.claude/settings.json resolves against
# whatever project is active at hook-run time, not $HOME, so it would be inert. Override HOME to
# a throwaway dir for this check; never touch the real $HOME.
fake_home="$tmp/fake-home"; mkdir -p "$fake_home"
user_out="$(HOME="$fake_home" "$HERE/install.sh" claude --user)"

# m14: --user must NOT install the project-level pieces. `$HOME/scripts/repo-config.sh` is
# never resolved (skills source it as a repo-relative path), and $HOME/.claude/rules would
# apply one repo's path scoping to every repo. Both are skipped, with a note saying so.
[[ ! -f "$fake_home/scripts/repo-config.sh" ]] || fail "--user installed scripts/repo-config.sh into \$HOME (never resolved there)"
[[ ! -d "$fake_home/.claude/rules" ]] || fail "--user installed .claude/rules into \$HOME (project-scoped rules)"
printf '%s\n' "$user_out" | grep -q "user scope skips" || fail "--user did not disclose the skipped project-level copies"
# The user-scope pieces that DO make sense still install.
[[ -f "$fake_home/.claude/repo-config.reference.md" ]] || fail "--user should still install the repo-config reference"
[[ -d "$fake_home/.claude/skills/dev-lifecycle" ]] || fail "--user should still install skills"

user_hookcmds="$(jq -r "$HOOK_CMDS" "$fake_home/.claude/settings.json")"
while IFS= read -r cmd; do
  case "$cmd" in
    "$fake_home"/.claude/hooks/*) [[ -f "$cmd" ]] || fail "--user hook command points at a nonexistent script: $cmd" ;;
    .claude/hooks/*) fail "--user scope left a relative hook command (inert outside \$HOME's active-project cwd): $cmd" ;;
    *) fail "unexpected --user hook command shape: $cmd" ;;
  esac
done <<EOF
$user_hookcmds
EOF
# A second --user run must not duplicate hooks (earlier commands are absolute, base ones relative).
n1="$(jq '[.hooks[][].hooks[]] | length' "$fake_home/.claude/settings.json")"
HOME="$fake_home" "$HERE/install.sh" claude --user >/dev/null
n2="$(jq '[.hooks[][].hooks[]] | length' "$fake_home/.claude/settings.json")"
[[ "$n1" = "$n2" ]] || fail "--user re-run duplicated hooks ($n1 -> $n2)"

# User installs substitute the absolute root without splitting a custom quoted word.
quoted_home="$tmp/quoted user's home"
mkdir -p "$quoted_home/.claude/hooks"
for name in '.format.sh' 'format(legacy).sh' 'format+extra@team.sh'; do
  printf '#!/usr/bin/env bash\nprintf "custom hook\\n"\n' > "$quoted_home/.claude/hooks/$name"
  chmod +x "$quoted_home/.claude/hooks/$name"
done
cat > "$quoted_home/.claude/settings.json" <<'JSON'
{"hooks":{"PostToolUse":[
  {"matcher":"Bash","hooks":[{"type":"command","command":"\"${CLAUDE_PROJECT_DIR}/.claude/hooks/.format.sh\""}]},
  {"matcher":"Bash","hooks":[{"type":"command","command":"\"${CLAUDE_PROJECT_DIR}/.claude/hooks/format(legacy).sh\""}]},
  {"matcher":"Bash","hooks":[{"type":"command","command":"\"${CLAUDE_PROJECT_DIR}/.claude/hooks/format+extra@team.sh\""}]},
  {"matcher":"Bash","hooks":[{"type":"command","command":"bash -e \"${CLAUDE_PROJECT_DIR}/.claude/hooks/.format.sh\""}]},
  {"matcher":"Bash","hooks":[{"type":"command","command":"bash -c \"${CLAUDE_PROJECT_DIR}/.claude/hooks/.format.sh\""}]},
  {"matcher":"Bash","hooks":[{"type":"command","command":"env HOOK_MODE=check \"${CLAUDE_PROJECT_DIR}/.claude/hooks/.format.sh\""}]},
  {"matcher":"Bash","hooks":[{"type":"command","command":"\"${CLAUDE_PROJECT_DIR}/.claude/hooks/.format.sh\"; printf 'suffix\\n'"}]},
  {"matcher":"Bash","hooks":[{"type":"command","command":"\"${CLAUDE_PROJECT_DIR}/.claude/hooks/./.format.sh\""}]},
  {"matcher":"Bash","hooks":[{"type":"command","command":"\"${CLAUDE_PROJECT_DIR}/.claude/hooks/../.format.sh\""}]},
  {"matcher":"Bash","hooks":[{"type":"command","command":"bash .claude/hooks/.format.sh"}]}
]}}
JSON
# An arbitrary shell word that resembles a raw legacy install path must remain intact.
custom_absolute="printf $quoted_home/.claude/hooks/.format.sh'"
bash -n -c "$custom_absolute"
legacy_base="$quoted_home/.claude/hooks/destructive-commands.sh"
jq --arg cmd "$custom_absolute" --arg legacy "$legacy_base" '
    .hooks.PostToolUse += [{matcher:"Bash", hooks:[{type:"command", command:$cmd}]}] |
    .hooks.PreToolUse = [
      {matcher:"Bash", hooks:[{type:"command", command:$legacy}]},
      {matcher:"Read", hooks:[{type:"command", command:"\"${CLAUDE_PROJECT_DIR}/.claude/hooks/./protect-env-files.sh\""}]}
    ]' \
  "$quoted_home/.claude/settings.json" > "$quoted_home/.claude/local-settings.json"
mv "$quoted_home/.claude/local-settings.json" "$quoted_home/.claude/settings.json"
for install in first refresh; do
  HOME="$quoted_home" "$HERE/install.sh" claude --user >/dev/null
  expected_base="$(jq -nr --arg path "$quoted_home/.claude/hooks/" "$SH_QUOTE_FILTER")destructive-commands.sh"
  expected_interpreter="bash $(jq -nr --arg path "$quoted_home/.claude/hooks/" "$SH_QUOTE_FILTER").format.sh"
  jq -e --arg command "$expected_interpreter" '[.hooks.PostToolUse[].hooks[].command | select(. == $command)] | length == 1' \
    "$quoted_home/.claude/settings.json" >/dev/null || fail "$install lost or duplicated the interpreter hook"
  jq -e --arg original '"${CLAUDE_PROJECT_DIR}/.claude/hooks/../.format.sh"' \
    '[.hooks.PostToolUse[].hooks[].command | select(. == $original)] | length == 1' \
    "$quoted_home/.claude/settings.json" >/dev/null || fail "$install rewrote an unsupported path"
  jq -e --arg command "$custom_absolute" '[.hooks.PostToolUse[].hooks[].command | select(. == $command)] | length == 1' \
    "$quoted_home/.claude/settings.json" >/dev/null || fail "$install changed an adopter-supplied absolute command"
  jq -e --arg command "$expected_base" '[.hooks.PreToolUse[].hooks[].command | select(. == $command)] | length == 1' \
    "$quoted_home/.claude/settings.json" >/dev/null || fail "$install lost the managed hook or duplicated it"
  jq -e --arg command "$legacy_base" '[.hooks.PreToolUse[].hooks[].command | select(. == $command)] | length == 0' \
    "$quoted_home/.claude/settings.json" >/dev/null || fail "$install retained the old raw managed hook"
  jq -e '[.hooks.PreToolUse[].hooks[].command | select(contains("protect-env-files.sh"))] | length == 1' \
    "$quoted_home/.claude/settings.json" >/dev/null || fail "$install duplicated a managed hook with a literal ./ segment"
  for name in '.format.sh' './.format.sh' 'format(legacy).sh' 'format+extra@team.sh'; do
    expected="$(jq -nr --arg path "$quoted_home/.claude/hooks/$name" "$SH_QUOTE_FILTER")"
    actual="$(jq -r --arg command "$expected" '.hooks.PostToolUse[].hooks[].command | select(. == $command)' "$quoted_home/.claude/settings.json")"
    [[ "$actual" == "$expected" ]] || fail "$install lost the absolute quoted custom hook: $name"
    [[ "$(env -u CLAUDE_PROJECT_DIR bash -c "$actual")" == 'custom hook' ]] \
      || fail "$install custom hook did not resolve without CLAUDE_PROJECT_DIR"
  done
  literal_path="$(jq -nr --arg path "$quoted_home/.claude/hooks/.format.sh" "$SH_QUOTE_FILTER")"
  for prefix in 'bash -e' 'env HOOK_MODE=check'; do
    expected="$prefix $literal_path"
    jq -e --arg command "$expected" '[.hooks.PostToolUse[].hooks[].command | select(. == $command)] | length == 1' \
      "$quoted_home/.claude/settings.json" >/dev/null || fail "$install did not re-anchor a quoted hook after $prefix"
    [[ "$(env -u CLAUDE_PROJECT_DIR bash -c "$expected")" == 'custom hook' ]] \
      || fail "$install custom hook after $prefix did not resolve without CLAUDE_PROJECT_DIR"
  done
  jq -e --arg command 'bash -c "${CLAUDE_PROJECT_DIR}/.claude/hooks/.format.sh"' \
    '[.hooks.PostToolUse[].hooks[].command | select(. == $command)] | length == 1' \
    "$quoted_home/.claude/settings.json" >/dev/null || fail "$install rewrote a quoted shell program as a filename"
  expected="$(jq -nr --arg path "$quoted_home/.claude/hooks/.format.sh" "$SH_QUOTE_FILTER")"'; printf '\''suffix\n'\'''
  actual="$(jq -r --arg command "$expected" '.hooks.PostToolUse[].hooks[].command | select(. == $command)' "$quoted_home/.claude/settings.json")"
  [[ "$actual" == "$expected" ]] || fail "$install lost a quoted hook followed by a shell separator"
  [[ "$(env -u CLAUDE_PROJECT_DIR bash -c "$actual")" == $'custom hook\nsuffix' ]] \
    || fail "$install changed the behavior of a quoted hook followed by a shell separator"
done

# A user-selected dotfiles root can be a symlink. Keep its lock keys and hook
# commands stable across refreshes, while treating nested links as local.
linked_home="$tmp/personal"; dotfiles="$tmp/dotfiles/claude"; outside="$tmp/unrelated"
mkdir -p "$linked_home" "$dotfiles" "$outside"
ln -s "$dotfiles" "$linked_home/.claude"
HOME="$linked_home" "$HERE/install.sh" claude --user >/dev/null
[[ -L "$linked_home/.claude" && -f "$dotfiles/skills/ci-status/SKILL.md" ]] || fail "linked personal install"
jq -e 'has(".claude/skills/ci-status")' "$dotfiles/.agentic-dev-tooling.lock" >/dev/null || fail "linked personal lock keys"
hook_count="$(jq '[.hooks[][].hooks[]] | length' "$dotfiles/settings.json")"
ln -s "$outside/settings-sentinel" "$dotfiles/settings.json.tmp"
HOME="$linked_home" "$HERE/install.sh" claude --user >/dev/null
[[ ! -e "$outside/settings-sentinel" ]] || fail "linked settings temp redirected a write"
jq -e --arg prefix "$linked_home/.claude/hooks/" --argjson count "$hook_count" '
  [.hooks[][].hooks[].command] | length == $count and all(.[]; startswith($prefix))
' "$dotfiles/settings.json" >/dev/null || fail "linked user refresh changed hook wiring"

if "$HERE/install.sh" claude --project "$linked_home" >/dev/null 2>&1; then
  fail "project install accepted a linked .claude directory"
fi
mv "$dotfiles/skills" "$dotfiles/previous-skills"
ln -s "$outside" "$dotfiles/skills"
if HOME="$linked_home" "$HERE/install.sh" claude --user >/dev/null 2>&1; then
  fail "personal install followed a nested skills link"
fi
[[ -z "$(ls -A "$outside")" ]] || fail "personal install wrote through a nested link"

# IMPORTANT 4: --with-fleet positive path -- a fresh target should get the fleet skill/hook and
# the session-management MCP note (the earlier test only checked fleet is ABSENT without the flag).
fleet_target="$tmp/fleet-target"; mkdir -p "$fleet_target"; git -C "$fleet_target" init -q
fleet_out="$("$HERE/install.sh" claude --project "$fleet_target" --with-fleet)"
[[ -d "$fleet_target/.claude/skills/supervise" ]] || fail "--with-fleet did not install skills/supervise"
[[ -f "$fleet_target/.claude/hooks/session-handshake.sh" ]] || fail "--with-fleet did not install hooks/session-handshake.sh"
printf '%s\n' "$fleet_out" | grep -q "mcp__ccd_session_mgmt" || fail "--with-fleet output missing the session-management MCP note"

# Re-syncs never wire one hook twice: spellings of the same file ("./x.sh", "bash x.sh"),
# a bare entry next to its anchored copy, and the same matcher in another order are one hook.
# An adopter's own hook in a shared entry is kept.
dups="$tmp/dup-hooks"; mkdir -p "$dups/.claude"; git -C "$dups" init -q
dc=.claude/hooks/destructive-commands.sh; ps=.claude/hooks/protect-sensitive.sh
anchored='"${CLAUDE_PROJECT_DIR:-.}"/'
for case_json in \
  "$(jq -n --arg c "./$dc" '[{matcher:"Bash",hooks:[{type:"command",command:$c}]}]')" \
  "$(jq -n --arg c "bash $dc" '[{matcher:"Bash",hooks:[{type:"command",command:$c}]}]')" \
  "$(jq -n --arg a "$dc" --arg b "$anchored$dc" '[{matcher:"Bash",hooks:[{type:"command",command:$a}]},{matcher:"Bash",hooks:[{type:"command",command:$b}]}]')" \
  "$(jq -n --arg a "$ps" '[{matcher:"Edit",hooks:[{type:"command",command:$a}]},{matcher:"Write",hooks:[{type:"command",command:$a}]}]')" \
  "$(jq -n --arg a "$dc" '[{matcher:"Bash",hooks:[{type:"command",command:"./my-hook.sh"},{type:"command",command:$a}]},{matcher:"Bash",hooks:[{type:"command",command:$a}]}]')"; do
  jq -n --argjson pre "$case_json" '{hooks:{PreToolUse:$pre}}' > "$dups/.claude/settings.json"
  for _ in 1 2; do "$HERE/install.sh" claude --project "$dups" >/dev/null || fail "install into a project with duplicate hook spellings failed"; done
  for hook in destructive-commands protect-sensitive; do
    n=$(jq --arg h "$hook" '[.hooks.PreToolUse[].hooks[] | select(.command | test($h))] | length' "$dups/.claude/settings.json")
    [[ "$n" == 1 ]] || fail "$hook wired $n times after re-sync (case: $case_json)"
  done
done
jq -e '[.hooks.PreToolUse[].hooks[].command] | index("./my-hook.sh") != null' "$dups/.claude/settings.json" >/dev/null \
  || fail "dedupe dropped the adopter's own hook"
# A narrower adopter entry in another spelling is widened, never left short of the base matcher.
jq -n --arg a "./$ps" '{hooks:{PreToolUse:[{matcher:"Edit",hooks:[{type:"command",command:$a}]}]}}' > "$dups/.claude/settings.json"
"$HERE/install.sh" claude --project "$dups" >/dev/null || fail "install over a narrow ./ hook entry failed"
want=$(jq -r '.hooks.PreToolUse[] | select(any(.hooks[]; .command | test("protect-sensitive"))) | .matcher | split("|") | sort | join("|")' "$HERE/config/base.settings.json")
got=$(jq -r '[.hooks.PreToolUse[] | select(any(.hooks[]; .command | test("protect-sensitive"))) | .matcher | split("|")[]] | unique | join("|")' "$dups/.claude/settings.json")
[[ "$got" == "$want" ]] || fail "narrow ./ protect-sensitive entry covers $got, want $want"

echo ok
