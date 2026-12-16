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
T="$(cd "$(mktemp -d)" && pwd -P)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home"; mkdir -p "$HOME/.claude"
MAIN="$T/main"; WT="$MAIN/.claude/worktrees/wt"
NFAIL=0; NPASS=0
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
# CLAUDE_PROJECT_DIR=MAIN, as a worktree session runs it.
expect() {
  local want="$1" name="$2" cwdf="$3" kind="$4" arg="$5" j rc err
  if [[ "$kind" == edit ]]; then
    j=$(jq -n --arg c "$cwdf" --arg a "$arg" '{tool_name:"Edit",tool_input:{file_path:$a}} + (if $c == "-" then {} else {cwd:$c} end)')
  else
    j=$(jq -n --arg c "$cwdf" --arg a "$arg" '{tool_name:"Bash",tool_input:{command:$a}} + (if $c == "-" then {} else {cwd:$c} end)')
  fi
  err=$(cd "$MAIN" && printf '%s' "$j" | CLAUDE_PROJECT_DIR="$MAIN" bash "${HOOKPATH:-$HOOK}" 2>&1 >/dev/null); rc=$?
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
  && echo '{"hooks":{"protected_patterns":[]}}' > .claude/repo-config.json ) || { echo "FAIL: nested fixture" >&2; exit 1; }
marker "$WT/services" "auth/login.go"
expect 2 "F1 a nested repo's marker does not authorize an Edit from inside it" "$WT/services" edit "$WT/$L"
expect 2 "F2 a nested repo's marker does not authorize a relative Bash write from inside it" "$WT/services" bash "echo x > auth/login.go"
expect 2 "F3 a nested repo's empty config does not lift protection" "$WT/services" bash "rm -rf auth"
rm -rf "$WT/services/.git" "$WT/services/.claude"

expect 2 "G1 a Bash call whose cwd cannot be entered is blocked" "$T/missing" bash "echo x > src/util.go"
expect 0 "G2 an unprotected relative write in the worktree is allowed" "$WT" bash "echo x > src/util.go"

# The worktree's config can add protection but never remove what the project directory's
# config protects, committed or not.
reset_markers
cp "$MAIN/.claude/repo-config.json" "$T/rc.bak"
echo '{"hooks":{"protected_patterns":["/auth/","/src/"]}}' > "$MAIN/.claude/repo-config.json"
echo '{"hooks":{"protected_patterns":[]}}' > "$WT/.claude/repo-config.json"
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
expect 2 "M17 a * glob under the home .claude folder is blocked" "$MAIN" bash 'cp /tmp/m.txt $HOME/.claude/h*/k/m.txt'
expect 2 "M18 mv into a variable-built folder is caught by the walk" "$MAIN" bash 'd=~/.claude/hook; mv /tmp/m.txt ${d}-bypass/k/'
expect 0 "M19 a glob in the project's own .claude folder still runs" "$MAIN" bash 'ls .claude/*.json'
expect 2 "M21 ANSI-C quoting is blocked" "$MAIN" bash "echo x > ~/.claude/\$'\\x68ook-bypass'/x.txt"
expect 2 "M22 a command substitution is blocked" "$MAIN" bash 'echo x > ~/.claude/$(printf hook)-bypass/x.txt'
expect 2 "M23 a backtick substitution is blocked" "$MAIN" bash 'echo x > ~/.claude/`printf hook`-bypass/x.txt'
expect 2 "M24 cd home, then a built name under .claude, is blocked" "$MAIN" bash 'cd ~; echo x > .claude/$(printf hook)-bypass/x.txt'
expect 2 "M25 \$HOME/.claude with any expansion is refused" "$MAIN" bash 'ls ${HOME}/.claude/settings.json'
expect 2 "M28 a variable named like HOME is refused" "$MAIN" bash 'homex=~/.claude/hook; echo x > $homex-bypass/x.txt'
expect 2 "M29 cd with an option, then a built name, is refused" "$MAIN" bash 'cd -P ~ && echo x > .claude/$(printf hook)-bypass/x.txt'
expect 2 "M30 pushd, then a built name, is refused" "$MAIN" bash 'pushd ~ >/dev/null; echo x > .claude/`printf hook`-bypass/x.txt'
expect 2 "M31 an odd home spelling with an expansion is refused" "$MAIN" bash 'echo x > ~//./.claude/$(printf hook)-bypass/x.txt'
expect 2 "M32 a relative .claude run from the home folder is refused" "$HOME" bash 'echo x > .claude/$(printf hook)-bypass/x.txt'
expect 0 "M33 a plain ~/.claude path with no expansion still runs" "$MAIN" bash 'ls ~/.claude'
expect 2 "M34 a glob inside the .claude name is refused" "$MAIN" bash 'echo x > ~/.c*/h*/k/b.txt'
expect 2 "M35 cd home, then a glob inside the dot name, is refused" "$MAIN" bash 'cd ~; echo x > .c*/h*/k/b.txt'
expect 2 "M36 dotglob with a plain glob is refused" "$MAIN" bash 'shopt -s dotglob; echo x > ~/*laude/h*/k/b.txt'
expect 0 "M37 a glob after a dot folder still runs" "$MAIN" bash 'ls .github/*.yml'
expect 2 "M39 git -C home, then a built name, is refused" "$MAIN" bash 'git -C ~ status; echo x > .claude/$(printf hook)-bypass/x'
expect 2 "M40 env --chdir is refused" "$MAIN" bash 'env --chdir ~ sh -c "echo x > .claude/\$(printf hook)-bypass/x"'
expect 2 "M41 find -execdir is refused" "$MAIN" bash 'find ~ -maxdepth 0 -execdir sh -c "echo x > .claude/\$(printf hook)-bypass/x" \;'
ln -s "$HOME" "$T/homelink"
expect 2 "M42 running from a link to home is refused" "$T/homelink" bash 'echo x > .claude/$(printf hook)-bypass/x'
mv "$MAIN/.claude" "$T/mainclaude"; ln -s "$HOME/.claude" "$MAIN/.claude"
expect 2 "M43 a project .claude that links to ~/.claude is refused" "$MAIN" bash 'echo x > .claude/$(printf hook)-bypass/x'
rm "$MAIN/.claude"; mv "$T/mainclaude" "$MAIN/.claude"
expect 2 "M44 GLOBIGNORE with a glob is refused" "$MAIN" bash 'GLOBIGNORE=x; echo x > ~/*laude/h*/k/b.txt'
expect 2 "M45 a home path with a brace expansion is refused" "$MAIN" bash 'echo x > ~/{.cl,}aude/hook-by{pass,}/k/b'
expect 2 "M46 a home path with a built dot name is refused" "$MAIN" bash 'echo x > ~/$(printf .c)laude/x'
expect 2 "M47 \$HOME with another expansion is refused" "$MAIN" bash 'echo x > $HOME/$(printf .claude)/x'
expect 0 "M48 an exact \$HOME path with no other expansion still runs" "$MAIN" bash 'ls $HOME'
expect 0 "M49 a variable with no home path still runs" "$MAIN" bash 'x=1; echo $x > src/out.txt'
echo '{"hooks":{"protected_patterns":[]}}' > "$MAIN/.claude/repo-config.json"
expect 2 "M38 nothing protected: a glob inside the .claude name is still refused" "$MAIN" bash 'echo x > ~/.c*/h*/k/b.txt'
cp "$T/rc.bak" "$MAIN/.claude/repo-config.json"
expect 0 "M26 a variable beside the project's .claude still runs" "$MAIN" bash 't=$(mktemp); jq . .claude/repo-config.json > "$t"'
[[ ! -e "$HOME/.claude/hook-bypass" ]] || { NFAIL=$((NFAIL+1)); echo "FAIL M9 the hook created the marker folder"; }
# With nothing protected a marker grants nothing, so the folder check is skipped too.
echo '{"hooks":{"protected_patterns":[]}}' > "$MAIN/.claude/repo-config.json"
expect 2 "M10 nothing protected: the marker folder is still guarded (markers are global)" "$MAIN" bash 'echo x > ~/.claude/hook-bypass/k/b.txt'
expect 0 "M20 nothing protected: other writes skip the walk" "$MAIN" bash 'echo x > src/util.go'
expect 2 "M27 nothing protected: a variable-built name is still blocked" "$MAIN" bash 'd=~/.claude/hook; echo x > ${d}-bypass/k/b.txt'
cp "$T/rc.bak" "$MAIN/.claude/repo-config.json"

echo "passed: $NPASS   failed: $NFAIL"
[[ "$NFAIL" -eq 0 ]]
