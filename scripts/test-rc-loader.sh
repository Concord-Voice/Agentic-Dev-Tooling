#!/usr/bin/env bash
# Runs the trusted config loader from dev-lifecycle/SKILL.md against throwaway repos.
# The loader must tell "the default branch ships no config" (absent) apart from every
# case where a config exists but cannot be trusted or read (FATAL). Phase 7.5 and the
# quality gate treat absent as "nothing configured", so a wrong absent is a skipped gate.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SKILL="$ROOT/plugins/core-lifecycle/skills/dev-lifecycle/SKILL.md"
PASS=0; FAIL=0
ok()  { echo "  ✓ $1"; PASS=$((PASS+1)); }
bad() { echo "  ✗ $1 — $2"; FAIL=$((FAIL+1)); }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
# The first `> ```bash` fence after the "Load the helper once" note is the loader.
awk '/^> Load the helper once/{f=1} f&&/^> ```bash$/{g=1; next} g&&/^> ```$/{exit} g{sub(/^> ?/,""); print}' \
  "$SKILL" > "$WORK/loader.sh"
[[ -s "$WORK/loader.sh" ]] || { echo "could not extract the loader"; exit 1; }
mkdir -p "$WORK/bin"; printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/gh"; chmod +x "$WORK/bin/gh"   # no API: use origin/HEAD

# <name> <config-kind: none|file|symlink>
mkrepo() {
  local name="$1" kind="$2"; local r="$WORK/$name"; git init -q "$r"; git -C "$r" config user.email t@t; git -C "$r" config user.name t
  mkdir -p "$r/scripts" "$r/.claude"
  printf 'rc_get() { printf %%s "$2"; }\n' > "$r/scripts/repo-config.sh"
  case "$kind" in
    file) printf '{"bots":[]}\n' > "$r/.claude/repo-config.json" ;;
    symlink) ln -s /etc/hostname "$r/.claude/repo-config.json" ;;
    *) ;;   # none: the default branch ships no config
  esac
  git -C "$r" add -A; git -C "$r" commit -qm init
  git -C "$r" update-ref refs/remotes/origin/main HEAD
  git -C "$r" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  echo "$r"
}
# Prints STATE=<state> LEN=<n> and the exit code; stderr to $WORK/err.
run() {
  local repo="$1" state="${2:-}"
  (cd "$repo" && PATH="$WORK/bin:$PATH" RC_TRUSTED_STATE="$state" bash -c \
    'source "$0" || exit 1; echo "STATE=${RC_TRUSTED_STATE:-unset} LEN=${#RC_TRUSTED_CFG}"' "$WORK/loader.sh") 2>"$WORK/err"
}

r="$(mkrepo present file)"; out="$(run "$r")"; rc=$?
[[ $rc -eq 0 ]] && grep -q 'STATE=present LEN=1[0-9]' <<<"$out" && ok "regular config → present, read" || bad "present" "rc=$rc out=[$out]"

r="$(mkrepo absent none)"; out="$(run "$r")"; rc=$?
[[ $rc -eq 0 ]] && grep -q 'STATE=absent LEN=0' <<<"$out" && ok "no config on the default branch → absent" || bad "absent" "rc=$rc out=[$out]"

r="$(mkrepo symlink symlink)"; out="$(run "$r")"; rc=$?
[[ $rc -ne 0 ]] && grep -q 'not a regular file' "$WORK/err" && ok "symlinked config → FATAL" || bad "symlink" "rc=$rc out=[$out]"

# Listed in the tree but the blob is gone (a partial clone that never fetched it).
r="$(mkrepo unreadable file)"
blob="$(git -C "$r" rev-parse HEAD:.claude/repo-config.json)"
rm -f "$r/.git/objects/${blob:0:2}/${blob:2}"
out="$(run "$r")"; rc=$?
[[ $rc -ne 0 ]] && grep -q 'could not read the default-branch' "$WORK/err" && ok "listed but unreadable → FATAL, not absent" || bad "unreadable" "rc=$rc out=[$out]"

# A state left in the environment by an earlier run must not survive a FATAL.
out="$(run "$r" absent)"; rc=$?
[[ $rc -ne 0 ]] && ! grep -q 'STATE=absent' <<<"$out" && ok "stale RC_TRUSTED_STATE is cleared before the read" || bad "stale state" "rc=$rc out=[$out]"

# The loader's temp copy of the config is readable during the call and gone after it.
# (Record the path in the call: BSD mktemp ignores TMPDIR, so a TMPDIR scan proves nothing.)
r="$(mkrepo cleanup file)"
out="$(cd "$r" && PATH="$WORK/bin:$PATH" bash -c \
  'source "$0" || exit 1; [[ -s "$RC_FILE" ]] && printf "READABLE %s" "$RC_FILE"' "$WORK/loader.sh" 2>"$WORK/err")"; rc=$?
tmpf="${out#READABLE }"
[[ $rc -eq 0 && "$out" == READABLE\ /* && ! -e "$tmpf" ]] && ok "temp config readable in the call, removed on exit" || bad "temp cleanup" "rc=$rc out=[$out]"

# Sourcing the loader twice in one shell removes the first copy too, not only the last.
out="$(cd "$r" && PATH="$WORK/bin:$PATH" bash -c \
  'source "$0" || exit 1; a="$RC_FILE"; source "$0" || exit 1; printf "%s %s" "$a" "$RC_FILE"' "$WORK/loader.sh" 2>"$WORK/err")"; rc=$?
read -r f1 f2 <<<"$out"
[[ $rc -eq 0 && -n "$f1" && -n "$f2" && "$f1" != "$f2" && ! -e "$f1" && ! -e "$f2" ]] && ok "re-sourced loader leaves no copy behind" || bad "re-source cleanup" "rc=$rc out=[$out]"

# weekly-deps --org: the per-repository block reuses the Phase 0 copy, or makes its own, and both go on exit.
WD="$ROOT/plugins/release-ops/skills/weekly-deps/SKILL.md"
awk '/^\*\*3\. Config is loaded per repository/{f=1} f&&/^```bash$/{g=1; next} g&&/^```$/{exit} g{print}' "$WD" > "$WORK/org.sh"
if [[ -s "$WORK/org.sh" ]]; then
  out="$(cd "$r" && PATH="$WORK/bin:$PATH" OWNER_REPO=o/r bash -c \
    'source "$0" || exit 1; a="$RC_FILE"; source "$1"; printf "%s %s" "$a" "$RC_FILE"' "$WORK/loader.sh" "$WORK/org.sh" 2>"$WORK/err")"; rc=$?
  read -r f1 f2 <<<"$out"
  [[ $rc -eq 0 && -n "$f1" && "$f1" == "$f2" && ! -e "$f1" ]] && ok "--org block reuses the Phase 0 copy, removed on exit" || bad "--org reuse" "rc=$rc out=[$out]"
  out="$(cd "$r" && PATH="$WORK/bin:$PATH" OWNER_REPO=o/r bash -c 'source "$0"; printf "%s" "$RC_FILE"' "$WORK/org.sh" 2>"$WORK/err")"; rc=$?
  [[ $rc -eq 0 && "$out" == /* && ! -e "$out" ]] && ok "--org block alone makes its own copy, removed on exit" || bad "--org alone" "rc=$rc out=[$out]"
else
  bad "--org block" "could not extract it from weekly-deps"
fi

# Every loader site in the skills carries the cleanup: a copy-paste slip at any of them fails here.
sites=0; badsites=0
while IFS= read -r line; do
  sites=$((sites+1))
  case "$line" in
    *'if [ -n "${RC_OWN:-}" ]; then rm -f "$RC_OWN"; fi; RC_FILE="$(mktemp)"; RC_OWN="$RC_FILE"; trap '"'"'rm -f "$RC_OWN"'"'"' EXIT'*) ;;
    *'RC_FILE="${RC_OWN:-$(mktemp)}"; RC_OWN="$RC_FILE"; trap '"'"'rm -f "$RC_OWN"'"'"' EXIT'*) ;;
    *) badsites=$((badsites+1)); echo "    unguarded: $line" ;;
  esac
done < <(grep -rh 'RC_FILE=.*mktemp' "$ROOT/plugins" --include=SKILL.md)
[[ $sites -ge 12 && $badsites -eq 0 ]] && ok "all $sites loader sites remove their copy on exit" || bad "loader sites" "sites=$sites unguarded=$badsites"

echo "─────────────"; echo "Passed: $PASS   Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
