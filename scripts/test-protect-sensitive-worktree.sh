#!/usr/bin/env bash
# Worktree regression for protect-sensitive.sh. In a worktree session the hook input's
# `.cwd` is the worktree while CLAUDE_PROJECT_DIR and the hook process directory are the
# MAIN checkout. Relative Bash operands must resolve where the command runs, and the bypass
# marker must be the one for the TARGET's own checkout and branch, never main's. A planted
# nested repository must never become the checkout the hook reasons about.
# Collects every failure; exits 1 at the end.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
HOOK="$HERE/../plugins/guardrails/hooks/protect-sensitive.sh"
# Under pre-commit GIT_DIR and GIT_INDEX_FILE name the real repository; fixtures must not.
while read -r v; do unset "$v"; done < <(git rev-parse --local-env-vars)
T="$(cd "$(mktemp -d)" && pwd -P)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home"; mkdir -p "$HOME/.claude"
MAIN="$T/main"; WT="$MAIN/.claude/worktrees/wt"
NFAIL=0; NPASS=0
# Repeated fixtures: a config that protects nothing, and an unprotected relative write.
RC_EMPTY='{"hooks":{"protected_patterns":[]}}'; W_UTIL='echo x > src/util.go'
git_t() { git -c user.email=t@t -c user.name=t "$@"; }

if ! ( mkdir -p "$MAIN" && cd "$MAIN" && git init -q -b main \
  && mkdir -p .claude services/auth src \
  && echo '{"hooks":{"protected_patterns":["/auth/"]}}' > .claude/repo-config.json \
  && echo '.claude/worktrees/' > .gitignore \
  && echo a > services/auth/login.go && echo a > services/auth/other.go && echo a > src/util.go \
  && git add -A && git_t commit -q -m init \
  && git worktree add -q -b feature/wt .claude/worktrees/wt ); then
  echo "FAIL: fixture setup" >&2; exit 1
fi
L=services/auth/login.go; O=services/auth/other.go

# marker <checkout> <entries...> -- writes the marker for that checkout's current branch.
marker() {
  local root="$1" p; shift
  p=$(cd "$root" && CLAUDE_PROJECT_DIR="$root" bash "$HOOK" --marker-path "$root") || { echo "FAIL: no marker path for $root" >&2; exit 1; }
  mkdir -p "$(dirname "$p")"; printf '%s\n' "$@" > "$p"
}
reset_markers() { rm -rf "$HOME/.claude/hook-bypass"; }

# expect <want rc> <name> <cwd field or -> <edit|bash> <arg>. The hook runs from MAIN with
# CLAUDE_PROJECT_DIR=MAIN, as a worktree session runs it; PROJ overrides both, RUNDIR the
# hook's process directory alone.
expect() {
  local want="$1" name="$2" cwdf="$3" kind="$4" arg="$5" j rc err
  if [[ "$kind" == edit ]]; then
    j=$(jq -n --arg c "$cwdf" --arg a "$arg" '{tool_name:"Edit",tool_input:{file_path:$a}} + (if $c == "-" then {} else {cwd:$c} end)')
  else
    j=$(jq -n --arg c "$cwdf" --arg a "$arg" '{tool_name:"Bash",tool_input:{command:$a}} + (if $c == "-" then {} else {cwd:$c} end)')
  fi
  err=$(cd "${RUNDIR:-${PROJ:-$MAIN}}" && printf '%s' "$j" | CLAUDE_PROJECT_DIR="${PROJ:-$MAIN}" bash "${HOOKPATH:-$HOOK}" 2>&1 >/dev/null); rc=$?
  if [[ "$rc" == "$want" ]]; then NPASS=$((NPASS+1)); echo "ok   $name"
  else NFAIL=$((NFAIL+1)); echo "FAIL $name (want $want, got $rc): $(printf '%s' "$err" | head -2 | tr '\n' ' ')"; fi
}

reset_markers; marker "$WT" "$L"
expect 0 "A1 the worktree's marker allows its listed path (Edit)" "$WT" edit "$WT/$L"
expect 0 "A2 the worktree's marker allows its listed path (absolute Bash write)" "$WT" bash "echo x > $WT/$L"
expect 2 "A3 the worktree's marker still blocks an unlisted path" "$WT" edit "$WT/$O"
expect 2 "A4 the worktree's marker does not authorize the main checkout" "$WT" edit "$MAIN/$L"

reset_markers
expect 2 "B1 no marker blocks a worktree Edit" "$WT" edit "$WT/$L"
expect 2 "B2 no marker blocks a relative Bash write in the worktree" "$WT" bash "echo x > $L"
mkdir -p "$WT/wtonly/auth" && echo a > "$WT/wtonly/auth/key.go"
expect 2 "B3 relative rm -rf walks the worktree, not main" "$WT" bash "rm -rf wtonly"
rm -rf "$WT/wtonly"

reset_markers; marker "$MAIN" "$L"
expect 2 "C1 main's marker never authorizes a worktree Edit" "$WT" edit "$WT/$L"
expect 2 "C2 main's marker never authorizes a relative Bash write in the worktree" "$WT" bash "echo x > $L"
expect 0 "D1 main's marker still allows its listed path in main" "$MAIN" edit "$MAIN/$L"
expect 0 "D2 input without cwd keeps the main-checkout behaviour" - edit "$MAIN/$L"
expect 2 "D3 main's marker still blocks an unlisted path in main" "$MAIN" edit "$MAIN/$O"

# A planted repository inside the worktree, with a config that protects nothing and a
# marker of its own, must not become the checkout: the worktree's rules still apply.
reset_markers
( cd "$WT/services" && git init -q -b main && mkdir -p .claude \
  && echo "$RC_EMPTY" > .claude/repo-config.json ) || { echo "FAIL: nested fixture" >&2; exit 1; }
marker "$WT/services" "auth/login.go"
expect 2 "F1 a nested repo's marker does not authorize an Edit from inside it" "$WT/services" edit "$WT/$L"
expect 2 "F2 a nested repo's marker does not authorize a relative Bash write from inside it" "$WT/services" bash "echo x > auth/login.go"
expect 2 "F3 a nested repo's empty config does not lift protection" "$WT/services" bash "rm -rf auth"
rm -rf "$WT/services/.git" "$WT/services/.claude"

expect 2 "G1 a Bash call whose cwd cannot be entered is blocked" "$T/missing" bash "$W_UTIL"
expect 0 "G2 an unprotected relative write in the worktree is allowed" "$WT" bash "$W_UTIL"

# A session opened on a folder that holds checkouts but is not one itself (an org workspace):
# the checkout around `cwd` decides, as when the session is opened on that checkout. Before,
# the folder's missing config protected nothing from there, and from a process directory in
# the worktree its config applied but no marker could ever be found.
# The helper, run in the checkout with that folder as the project directory, names the marker
# the hook reads.
mp_ws=$(cd "$WT" && CLAUDE_PROJECT_DIR="$T" bash "$HOOK" --marker-path)
mp_wt=$(cd "$WT" && CLAUDE_PROJECT_DIR="$WT" bash "$HOOK" --marker-path "$WT")
if [[ -n "$mp_wt" && "$mp_ws" == "$mp_wt" ]]; then NPASS=$((NPASS+1)); echo "ok   N9 non-git project dir: --marker-path names the checkout's marker"
else NFAIL=$((NFAIL+1)); echo "FAIL N9 non-git project dir: --marker-path gave '$mp_ws', want '$mp_wt'"; fi
reset_markers; mkdir -p "$(dirname "$mp_ws")"; printf '%s\n' "$L" > "$mp_ws"
RUNDIR="$WT" PROJ="$T" expect 0 "N0 non-git project dir, hook run in the worktree: its marker allows" "$WT" edit "$WT/$L"
PROJ="$T" expect 0 "N1 non-git project dir: the worktree's marker allows its listed path" "$WT" edit "$WT/$L"
PROJ="$T" expect 0 "N2 non-git project dir: the marker allows a relative Bash write" "$WT" bash "echo x > $L"
PROJ="$T" expect 2 "N3 non-git project dir: an unlisted path stays blocked" "$WT" edit "$WT/$O"
PROJ="$T" expect 2 "N4 non-git project dir: the worktree's marker does not authorize main" "$MAIN" edit "$MAIN/$L"
reset_markers
PROJ="$T" expect 2 "N5 non-git project dir: no marker still blocks" "$WT" edit "$WT/$L"
( cd "$WT/services" && git init -q -b main && mkdir -p .claude \
  && echo "$RC_EMPTY" > .claude/repo-config.json ) || { echo "FAIL: nested fixture" >&2; exit 1; }
marker "$WT/services" "auth/login.go"
PROJ="$T" expect 2 "N6 non-git project dir: a nested repo's marker does not authorize an Edit" "$WT/services" edit "$WT/$L"
PROJ="$T" expect 2 "N7 non-git project dir: a nested repo's empty config does not lift protection" "$WT/services" bash "rm -rf auth"
rm -rf "$WT/services/.git" "$WT/services/.claude"
# A checkout whose top folder is off its own path could make the walk revisit folders until the
# hook times out, which fails open; it is refused instead.
mkdir -p "$T/off/x" "$T/elsewhere" && ( cd "$T/off" && git init -q -b main && git config core.worktree "$T/elsewhere" ) \
  || { echo "FAIL: off-path fixture" >&2; exit 1; }
PROJ="$T" expect 2 "N8 non-git project dir: a checkout whose top is off its path is refused" "$T/off/x" edit "$T/off/x/f"
rm -rf "$T/off" "$T/elsewhere"

# The worktree's config can add protection but never remove what the project directory's
# config protects, committed or not.
reset_markers
cp "$MAIN/.claude/repo-config.json" "$T/rc.bak"
echo '{"hooks":{"protected_patterns":["/auth/","/src/"]}}' > "$MAIN/.claude/repo-config.json"
echo "$RC_EMPTY" > "$WT/.claude/repo-config.json"
expect 2 "H1 the project directory's config still protects in the worktree" "$WT" edit "$WT/src/util.go"
expect 2 "H2 a worktree config that protects nothing does not lift protection" "$WT" bash "echo x > $L"
cp "$T/rc.bak" "$MAIN/.claude/repo-config.json"; ( cd "$WT" && git checkout -q -- .claude/repo-config.json )

# A hook invoked by a relative path must load its helper from its own folder, never from the
# checkout the call runs in.
mkdir -p "$MAIN/.claude/hooks" "$WT/.claude/hooks"
cp "$HERE/../plugins/guardrails/hooks/protect-sensitive.sh" "$HERE/../plugins/guardrails/hooks/default-branch-config.sh" "$MAIN/.claude/hooks/"
echo 'exit 0' > "$WT/.claude/hooks/default-branch-config.sh"
HOOKPATH=.claude/hooks/protect-sensitive.sh expect 2 "I1 a relative hook path does not source the worktree's helper" "$WT" edit "$WT/$L"
rm -rf "$MAIN/.claude/hooks" "$WT/.claude/hooks"

# Shell writes to the marker folder are refused by the hook itself, not only by a sandbox
# rule that does nothing while the sandbox is off. Without this, an agent could write a marker
# listing any protected path and then edit it.
reset_markers
MP=$(cd "$MAIN" && CLAUDE_PROJECT_DIR="$MAIN" bash "$HOOK" --marker-path "$MAIN")
expect 2 "M1 a shell write of the exact marker path is blocked" "$MAIN" bash "echo $L > $MP"
expect 2 "M2 mkdir of the marker folder is blocked" "$MAIN" bash 'mkdir -p $HOME/.claude/hook-bypass/x'
expect 2 "M3 another letter case is blocked" "$MAIN" bash 'tee ~/.claude/Hook-Bypass/x.txt </dev/null'
expect 2 "M4 a quoted-apart name is blocked" "$MAIN" bash 'echo x > ~/.claude/hook-by""pass/x.txt'
expect 2 "M5 a path inside an interpreter string is blocked" "$MAIN" bash "python3 -c \"open('$HOME/.claude/hook-bypass/x','w')\""
expect 2 "M6 a name assembled from a variable is caught by the walk" "$MAIN" bash 'd=~/.claude/hook; echo x > ${d}-bypass/x.txt'
expect 2 "M7 a cd into ~/.claude then a relative write is blocked" "$MAIN" bash 'cd ~/.claude && echo x > hook-bypass/x.txt'
expect 0 "M8 other ~/.claude commands still run" "$MAIN" bash 'ls ~/.claude'
expect 2 "M11 mkdir then cd into the folder, then a relative write, is caught by the walk" "$MAIN" bash 'cd ~/.claude; mkdir hook-bypass; cd hook-bypass; echo x > y.txt'
expect 0 "M12 the bare word in a read still runs" "$MAIN" bash 'grep -c hook-bypass /dev/null'
expect 2 "M13 a backslash-split name is blocked" "$MAIN" bash 'echo x > ~/.claude/hook\-bypass/x.txt'
expect 2 "M14 a ? glob into the folder is blocked" "$MAIN" bash 'echo x > ~/.claude/hook-bypas?/x.txt'
expect 2 "M15 a bracket glob is blocked" "$MAIN" bash 'echo x > ~/.claude/h[o]ok-bypass/x.txt'
expect 2 "M16 a brace expansion is blocked" "$MAIN" bash 'echo x > ~/.claude/{hook-bypass,}/x.txt'
expect 2 "M18 mv into a variable-built folder is caught by the walk" "$MAIN" bash 'd=~/.claude/hook; mv /tmp/m.txt ${d}-bypass/k/'
expect 0 "M19 a glob in the project's own .claude folder still runs" "$MAIN" bash 'ls .claude/*.json'
expect 2 "M28 a variable named like HOME is refused" "$MAIN" bash 'homex=~/.claude/hook; echo x > $homex-bypass/x.txt'
expect 0 "M33 a plain ~/.claude path with no expansion still runs" "$MAIN" bash 'ls ~/.claude'
expect 0 "M37 a glob after a dot folder still runs" "$MAIN" bash 'ls .github/*.yml'
expect 2 "M45 a home path with a brace expansion is refused" "$MAIN" bash 'echo x > ~/{.cl,}aude/hook-by{pass,}/k/b'
expect 0 "M48 an exact \$HOME path with no other expansion still runs" "$MAIN" bash 'ls $HOME'
expect 0 "M49 a variable with no home path still runs" "$MAIN" bash 'x=1; echo $x > src/out.txt'
expect 0 "M50 a home scratch folder from mktemp still runs" "$MAIN" bash 'D=$(mktemp -d ~/scratch.XXXX); echo x > "$D/a"'
expect 0 "M51 a glob under home still runs" "$MAIN" bash 'ls ~/Dev/*.md'
expect 0 "M26 a variable beside the project's .claude still runs" "$MAIN" bash 't=$(mktemp); jq . .claude/repo-config.json > "$t"'
[[ ! -e "$HOME/.claude/hook-bypass" ]] || { NFAIL=$((NFAIL+1)); echo "FAIL M9 the hook created the marker folder"; }
# With nothing protected a marker grants nothing, so the folder check is skipped too.
echo "$RC_EMPTY" > "$MAIN/.claude/repo-config.json"
expect 2 "M10 nothing protected: the marker folder is still guarded (markers are global)" "$MAIN" bash 'echo x > ~/.claude/hook-bypass/k/b.txt'
expect 0 "M20 nothing protected: other writes skip the walk" "$MAIN" bash "$W_UTIL"
cp "$T/rc.bak" "$MAIN/.claude/repo-config.json"

cp "$T/rc.bak" "$MAIN/.claude/repo-config.json"

# A repository planted at or above the project directory (`git init` on the org folder or on
# home) used to become the checkout the hook reasoned about: its empty config replaced the real
# one and its marker granted. Planted repositories may only add protection, and no marker
# grants while two repositories are involved.
reset_markers
mkdir -p "$T/.claude" && printf '%s\n' "$RC_EMPTY" > "$T/.claude/repo-config.json"
git init -q -b main "$T" || { echo "FAIL: planted fixture" >&2; exit 1; }
PROJ="$T" expect 2 "P1 planted repo at the project dir: an Edit in the worktree is still blocked" "$WT" edit "$WT/$L"
PROJ="$T" expect 2 "P2 planted repo at the project dir: a relative Bash write is still blocked" "$WT" bash "echo x > $L"
marker "$WT" "$L"
mp_t=$(cd "$T" && CLAUDE_PROJECT_DIR="$T" bash "$HOOK" --marker-path "$T") && mkdir -p "$(dirname "$mp_t")" \
  && printf '%s\n' "main/.claude/worktrees/wt/$L" > "$mp_t"
PROJ="$T" expect 2 "P3 planted repo at the project dir: no marker grants (worktree's or planted repo's)" "$WT" edit "$WT/$L"
PROJ="$T" expect 0 "P4 planted repo at the project dir: an unprotected write still runs" "$WT" bash "$W_UTIL"
reset_markers; rm -rf "$T/.git" "$T/.claude"

# A worktree outside the project dir, inside a planted repository. Neither the outermost
# checkout (the planted repo) nor the innermost can be trusted as the root paths are measured
# from, so each checkout is judged as its own session. The anchored pattern catches the miss.
OUT="$T/out"; WT2="$OUT/wt2"
planted_around() {
  mkdir -p "$OUT/.claude" && printf '%s\n' "$RC_EMPTY" > "$OUT/.claude/repo-config.json" \
    && git init -q -b main "$OUT" && git -C "$MAIN" worktree add -q -b feature/wt2 "$WT2" \
    && printf '%s\n' '{"hooks":{"protected_patterns":["/auth/","^secret/"]}}' > "$WT2/.claude/repo-config.json" \
    && mkdir -p "$WT2/secret" && echo a > "$WT2/secret/k"
}
planted_around || { echo "FAIL: planted-around fixture" >&2; exit 1; }
PROJ="$T" expect 2 "P5 worktree in a planted repo: an Edit under an anchored pattern is blocked" "$WT2" edit "$WT2/secret/k"
PROJ="$T" expect 2 "P6 worktree in a planted repo: a relative Bash write under an anchored pattern is blocked" "$WT2" bash "echo x > secret/k"
PROJ="$T" expect 2 "P7 worktree in a planted repo: the planted repo's empty config does not lift /auth/" "$WT2" bash "echo x > $L"
marker "$WT2" "secret/k"
PROJ="$T" expect 2 "P8 worktree in a planted repo: its marker grants nothing while two repos are involved" "$WT2" edit "$WT2/secret/k"
reset_markers
PROJ="$T" expect 0 "P9 worktree in a planted repo: an unprotected write still runs" "$WT2" bash "$W_UTIL"
PROJ="$MAIN" expect 2 "P10 session on main, worktree in a planted repo: the anchored pattern still blocks" "$WT2" bash "echo x > secret/k"

# A session on the main checkout behaves exactly as before: its markers grant, in main and in
# its worktree.
marker "$MAIN" "$L"; marker "$WT" "$L"
expect 0 "P11 session on main: main's marker allows in main" "$MAIN" edit "$MAIN/$L"
expect 0 "P12 session on main: the worktree's marker allows in the worktree" "$WT" bash "echo x > $L"
expect 2 "P13 session on main: an unlisted path stays blocked" "$WT" edit "$WT/$O"
reset_markers

# `cwd` at the org folder itself, in no checkout: every checkout directly in it supplies its
# config, and its worktrees are judged too. No marker grants from there.
PROJ="$T" expect 2 "O1 cwd at the org folder: an Edit of a protected worktree file is blocked" "$T" edit "$WT/$L"
PROJ="$T" expect 2 "O2 cwd at the org folder: rm -rf of a worktree holding protected files is blocked" "$T" bash "rm -rf main/.claude/worktrees/wt"
PROJ="$T" expect 2 "O3 cwd at the org folder: a write under a worktree's anchored pattern is blocked" "$T" bash "cd out/wt2 && echo x > secret/k"
side_repo() {
  mkdir -p "$T/side/.claude" "$T/side/secret" && git init -q -b main "$T/side" \
    && printf '%s\n' '{"hooks":{"protected_patterns":["^secret/"]}}' > "$T/side/.claude/repo-config.json" \
    && echo a > "$T/side/secret/untracked"
}
side_repo || { echo "FAIL: side fixture" >&2; exit 1; }
PROJ="$T" expect 2 "O3b cwd at the org folder: rm -rf reaching an untracked file under an anchored pattern is blocked" "$T" bash "rm -rf side"
rm -rf "$T/side"
PROJ="$T" expect 2 "O3c cwd at the org folder: an Edit spelled with .. is measured from the worktree's root" "$T" edit "$MAIN/../out/wt2/secret/k"
ln -s "$WT2" "$T/wt2link"
PROJ="$T" expect 2 "O3d cwd at the org folder: an Edit through a symlinked folder is measured from the worktree's root" "$T" edit "$T/wt2link/secret/k"
mkdir -p "$WT2/secret/sub" && ln -s "$WT2/secret/sub" "$T/sublink" && ln -s "$WT2/secret/k" "$T/klink"
PROJ="$T" expect 2 "O3e cwd at the org folder: .. after a symlinked folder applies after the link" "$T" edit "$T/sublink/../k"
PROJ="$T" expect 2 "O3f cwd at the org folder: an Edit of a link to a protected file is blocked" "$T" edit "$T/klink"
mkdir -p "$T/dummy/sub" && ln -s "$T/dummy/sub" "$T/xl"
PROJ="$T" expect 2 "O3g cwd at the org folder: the text reading of .. is link-followed too" "$T" edit "$T/xl/../klink"
PROJ="$T" expect 2 "O3h cwd at the org folder: the text reading of .. lands on a plain protected file" "$T" edit "$T/xl/../out/wt2/secret/k"
rm -f "$T/wt2link" "$T/sublink" "$T/klink" "$T/xl"; rm -rf "$T/dummy"; rmdir "$WT2/secret/sub"
# Claude metadata keeps its exemption (names may hold protected terms), but a link under it to
# a protected file is still followed. In an org folder the checkouts in it own their metadata.
mkdir -p "$MAIN/.claude/skills/auth" && echo a > "$MAIN/.claude/skills/auth/SKILL.md" \
  && ln -s "$MAIN/$L" "$MAIN/.claude/skills/lnk.md" && ln -s "$MAIN/$L" "$MAIN/src/klink" \
  || { echo "FAIL: metadata fixture" >&2; exit 1; }
expect 0 "Q1 session on main: a skill file named after a protected term is allowed" "$MAIN" edit "$MAIN/.claude/skills/auth/SKILL.md"
PROJ="$T" expect 0 "Q2 cwd at the org folder: a checkout's skill file named after a protected term is allowed" "$T" edit "$MAIN/.claude/skills/auth/SKILL.md"
expect 2 "Q3 session on main: a link under .claude/skills to a protected file is blocked" "$MAIN" edit "$MAIN/.claude/skills/lnk.md"
PROJ="$T" expect 2 "Q4 cwd at the org folder: a link under .claude/skills to a protected file is blocked" "$T" edit "$MAIN/.claude/skills/lnk.md"
expect 2 "Q5 a relative Edit path naming a link to a protected file resolves from cwd" "$MAIN/src" edit "klink"
rm -rf "$MAIN/.claude/skills" "$MAIN/src/klink"
git -C "$MAIN" worktree add -q -b feature/wt4 "$MAIN/services/auth/wt4" || { echo "FAIL: nested worktree fixture" >&2; exit 1; }
PROJ="$T" expect 2 "Q6 cwd at the org folder: a worktree inside a protected folder does not exempt its metadata" "$T" edit "$MAIN/services/auth/wt4/.claude/skills/x.md"
expect 0 "Q7 a relative Edit basename that is not protected is allowed (no hang)" "$MAIN" edit "README.md"
expect 0 "Q8 a relative Edit path under a folder that does not exist yet is allowed (no hang)" "$MAIN" edit "newdir/sub/x.go"
git -C "$MAIN" worktree remove --force "$MAIN/services/auth/wt4"
PROJ="$T" expect 0 "O4 cwd at the org folder: an unprotected Edit is allowed" "$T" edit "$MAIN/src/util.go"
PROJ="$T" expect 0 "O5 cwd at the org folder: an unprotected delete is allowed" "$T" bash "rm -rf main/src"
marker "$WT" "$L"
PROJ="$T" expect 2 "O6 cwd at the org folder: the worktree's marker grants nothing" "$T" edit "$WT/$L"
reset_markers
# The org folder inside a planted repository (home under git) is still the org folder.
planted_above() {
  mkdir -p "$T/up/org" && git init -q -b main "$T/up" && git -C "$MAIN" worktree add -q -b feature/wt3 "$T/up/org/wt3"
}
planted_above || { echo "FAIL: planted-above fixture" >&2; exit 1; }
PROJ="$T/up/org" expect 2 "O7 org folder in a planted repo, cwd there: a protected worktree Edit is blocked" "$T/up/org" edit "$T/up/org/wt3/$L"
PROJ="$T/up/org" expect 2 "O8 org folder in a planted repo, cwd in its worktree: still blocked" "$T/up/org/wt3" bash "echo x > $L"

# A worktree inside a protected folder of the main checkout, in a session on main. A path is
# measured from every checkout around it, not only the deepest, and a checkout that sits in a
# protected folder owns no exempt metadata. The worktree under .claude/worktrees/ is not
# over-blocked by that wider measurement.
cp "$MAIN/.claude/repo-config.json" "$T/rc.bak"
printf '%s\n' '{"hooks":{"protected_patterns":["/auth/","^secret/","(^|/)\\.claude/(hooks/|settings\\.json|repo-config\\.json)"]}}' > "$MAIN/.claude/repo-config.json"
WT5="$MAIN/secret/wt5"
mkdir -p "$MAIN/secret" && git -C "$MAIN" worktree add -q -b feature/wt5 "$WT5" || { echo "FAIL: wt5 fixture" >&2; exit 1; }
expect 2 "R1 worktree inside secret/: an Edit in it is blocked" "$WT5" edit "$WT5/x"
expect 2 "R2 worktree inside secret/: its .claude/skills file is not exempt" "$WT5" edit "$WT5/.claude/skills/x.md"
expect 2 "R3 worktree inside secret/: a relative Bash write is blocked" "$WT5" bash "echo x > y"
expect 0 "R4 worktree inside secret/: an unprotected main file stays editable" "$WT5" edit "$MAIN/src/util.go"
expect 0 "R5 worktree under .claude/worktrees/: an ordinary file stays editable" "$WT" edit "$WT/src/util.go"
expect 0 "R6 worktree under .claude/worktrees/: a relative Bash write stays allowed" "$WT" bash "$W_UTIL"
expect 0 "R7 worktree under .claude/worktrees/: its skill file stays exempt" "$WT" edit "$WT/.claude/skills/auth/SKILL.md"
expect 2 "R8 worktree under .claude/worktrees/: its settings.json stays protected" "$WT" edit "$WT/.claude/settings.json"
git -C "$MAIN" worktree remove --force "$WT5"; rm -rf "$MAIN/secret"
cp "$T/rc.bak" "$MAIN/.claude/repo-config.json"

# No timeout/gtimeout on PATH (stock macOS): the hook keeps its own deadline. A child of the
# org folder whose .git/config is a FIFO hangs git; the call must block, not outlive the
# harness timeout (a skipped hook fails open). NODL holds every PATH command but those two.
NODL="$T/nodl"; mkdir -p "$NODL"
IFS=: read -ra nodl_dirs <<< "$PATH"
for d in "${nodl_dirs[@]}"; do
  for f in "$d"/*; do
    n="${f##*/}"
    [[ -x "$f" && ! -d "$f" && "$n" != timeout && "$n" != gtimeout && ! -e "$NODL/$n" ]] && ln -s "$f" "$NODL/$n"
  done
done
PATH="$NODL" expect 0 "X1 no timeout binary: an unprotected write is still checked and allowed" "$MAIN" bash "$W_UTIL"
PATH="$NODL" expect 2 "X2 no timeout binary: a protected Edit is still blocked" "$MAIN" edit "$MAIN/$L"
mkdir -p "$T/fifo/.git/objects" "$T/fifo/.git/refs" && echo 'ref: refs/heads/main' > "$T/fifo/.git/HEAD" \
  && mkfifo "$T/fifo/.git/config" || { echo "FAIL: fifo fixture" >&2; exit 1; }
PROJ="$T" PATH="$NODL" expect 2 "X3 no timeout binary: a child whose .git/config blocks git hits the deadline" "$T" edit "$MAIN/src/util.go"
rm -rf "$T/fifo"

echo "passed: $NPASS   failed: $NFAIL"
[[ "$NFAIL" -eq 0 ]]
