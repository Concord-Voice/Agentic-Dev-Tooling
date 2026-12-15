# `.claude/hooks/` — Inventory and Bypass Discipline

Hooks invoked by Claude Code per its settings file. Two delivery routes register them:

- **`install.sh claude`** merges the wiring in
  [`config/base.settings.json`](../../../config/base.settings.json) into
  `<root>/.claude/settings.json` (non-destructively — your own entries are kept).
- **Marketplace plugin install** registers them from this plugin's
  [`hooks/hooks.json`](hooks.json) instead; no settings.json edit is involved.

[`config/consumer-settings.example.json`](../../../config/consumer-settings.example.json)
is the fuller worked example — the same hooks plus per-hook `timeout` values, an
expanded permissions deny/allow list, and optional third-party hook entries.

## Hook inventory

| Hook | Tool | When it fires | What it does |
|---|---|---|---|
| [`auto-format.sh`](auto-format.sh) | PostToolUse(Edit/Write) | After every file edit | Runs the appropriate formatter (prettier, gofmt) on the changed file. |
| [`destructive-commands.sh`](destructive-commands.sh) | PreToolUse(Bash) | Before every Bash command | Blocks force-push (not `--force-with-lease`), `git reset --hard`, `git clean -f`, recursive `rm`, working-tree `git checkout`/`git restore`, `git branch -D`, `DROP TABLE`, `pkill`, etc. A best-effort regex guard: it covers common forms, not every shell construct, so keep the settings.json deny list too. Needs `perl` (standard on macOS and most Linux images) to read quoted spans; without it the hook blocks every Bash command. See "Scoped bypass channels" below. |
| [`detect-secrets.sh`](detect-secrets.sh) | UserPromptSubmit | On prompt submit | Scans the submitted prompt for likely secrets (AWS keys, GitHub tokens, PEM blobs, etc.) and blocks submission on a high-confidence match. |
| [`issue-creation-nudge.sh`](issue-creation-nudge.sh) | UserPromptSubmit | On prompt submit | When the prompt asks for a new GitHub issue, adds a one-line `additionalContext` that points Claude at `/issue-creation`. |
| [`protect-applied-migrations.sh`](protect-applied-migrations.sh) | PreToolUse(Edit/Write) | Before editing or overwriting a migration file | Blocks edits to migrations that already shipped to production. Write may create a new migration file, never overwrite one. |
| [`protect-env-files.sh`](protect-env-files.sh) | PreToolUse(Read/Edit/Write/Bash) | Before reading or editing `.env` files | Hard block on every `.env`, `.env.*` and `*.env` file except `.env.example`, including Bash commands that name one; env files must be edited by the operator on the server, not via agent. |
| [`protect-sensitive.sh`](protect-sensitive.sh) | PreToolUse(Edit/Write/Bash) | Before editing files matching `PROTECTED_PATTERNS`, including Bash writes (`sed -i`, `tee`, `>` and similar; a denylist, see the file header) | Blocks edits to security-sensitive paths (`/e2ee/`, `/crypto/`, `/auth/`, `/preload/`, `src/main/ipc/`, etc.) unless authorized via marker file. |
| [`test-reminder.sh`](test-reminder.sh) | PostToolUse(Edit/Write) | After editing a source file | Adds `additionalContext` with the repo's configured domain reminders and, when the expected test file is missing, its path. It reads `.claude/repo-config.json` from the default branch only, because a PR checkout controls its working-tree copy and this text reaches the model. Silent for test files and skipped extensions. |

## Configuration a pull request cannot weaken

A pull-request checkout controls its own `.claude/repo-config.json`. The hooks treat that copy by what it can do:

- `test-reminder.sh` passes config text to the model, so it reads only the default branch's copy.
- `protect-sensitive.sh` protects the union of the working-tree and default-branch `protected_patterns`. A PR can add a pattern, not remove one. Its bypass markers live in `~/.claude/hook-bypass/`, outside the repository.
- `protect-applied-migrations.sh` protects the migrations directory named by the working tree and the one named by the default branch.
- `issue-creation-nudge.sh` reads no configuration. Its context is one fixed sentence, and its only input is the user's own prompt.

[`default-branch-config.sh`](default-branch-config.sh) finds the default branch offline, first match wins: `refs/remotes/origin/HEAD`, then `init.defaultBranch` with an existing `origin/<name>`, then `origin/main`, then `origin/master`. It is sourced, not wired as a hook. The project root must be its own git toplevel. When nothing resolves, the reminder hook stays silent and the two guards use the working tree alone.

## Scoped bypass channels

A few hooks support per-invocation bypass to avoid friction for legitimate automation that the static block would otherwise prevent. **Each bypass is structurally narrow** (one specific operation, not a global escape hatch) and uses a different mechanism appropriate to the use case.

### `destructive-commands.sh` — env-var prefix for `git branch -D`

**Mechanism.** Prepend `env CLAUDE_HOOK_ALLOW_BRANCH_DELETE=1` to a `git branch -D <branch>` invocation:

```bash
env CLAUDE_HOOK_ALLOW_BRANCH_DELETE=1 git branch -D feature/foo-bar
```

The hook string-matches the prefix in the command text (NOT the inherited env var — see "Detection model" below), strips it, then validates the remainder is exactly `git branch -D <branch>` with no shell metacharacters. Any chained command, command-substitution, or branch name with `;` / `&&` / `||` / `` ` `` / `$()` re-triggers the standard block.

**Use case.** The `commit-commands:clean_gone` skill iterates over `[gone]` branches and calls `git branch -D` on each. Without this bypass, every `clean_gone` invocation hits the block and requires a 3-step chmod-dance workaround. With the bypass, the skill prepends the prefix to its inner `git branch -D` call and runs end-to-end.

**Detection model.** The hook runs in the shell that *receives* the command, not the shell that *executes* it — so the env var on the actual subprocess (`env VAR=1 cmd`) doesn't propagate to the hook's process. The hook must inspect the command STRING itself. This gives a stricter security guarantee: bypass is only honored when the command literally begins with the prefix; you can't trip it accidentally by exporting `CLAUDE_HOOK_ALLOW_BRANCH_DELETE=1` in your shell.

**Logging.** Every bypass invocation emits `BYPASS: branch delete authorized (CLAUDE_HOOK_ALLOW_BRANCH_DELETE=1): <command>` to stderr. Post-hoc transcript review can identify every bypass event.

**Out of scope.** The bypass is scoped to `git branch -D` ONLY. `git push --force`, `git reset --hard`, `rm -rf`, `pkill`, etc. continue to block unconditionally.

**Plugin-cache customization.** The `commit-commands:clean_gone` skill lives in the upstream plugin cache and must be customized to use the env prefix. The customization is documented in `.claude/rules/plugin-cache-customization.md` (installed there by `install.sh claude`; source: [`docs/rules/plugin-cache-customization.md`](../../../docs/rules/plugin-cache-customization.md)), and the bypass itself is covered by [`scripts/test-hooks.sh`](../../../scripts/test-hooks.sh). The auto-mode classifier blocks agent-side edits to upstream plugin files, so the customization is a one-time manual step after merge (re-applied after each plugin upgrade per the rule file's "Re-applying after a plugin upgrade" procedure).

### `protect-sensitive.sh` — marker file

**Mechanism.** Write a list of authorized file paths, relative to the project root, to `~/.claude/hook-bypass/<repo-key>/<branch-key>.txt`. The hook reads the file and allows edits to listed paths.

- `<repo-key>` is the canonical path of the directory Claude Code was opened in (`CLAUDE_PROJECT_DIR`, else the checkout's top level) without its leading `/`, with each `_` written as `_u`, each space as `_w` and each `/` as `__`. Two paths never share a key. A path with any other character outside `[A-Za-z0-9._ /-]` gets no marker.
- `<branch-key>` is the current branch encoded the same way: each `_` as `_u`, then each `/` as `__`. A branch with a character outside `[A-Za-z0-9._/-]` gets no marker.
- `bash .claude/hooks/protect-sensitive.sh --marker-path [project-dir]` prints the path for the current branch.

The hook reads markers only from your home folder, never from the repository, so a pull request cannot supply one. It refuses a marker when the marker or any folder from `~/.claude` down to it is a symlink, is not owned by you, or is spelled differently on disk (another letter case, for example). Write the marker yourself, in your own terminal. The hook does not parse shell commands for marker writes; the settings `install.sh` merges guard the folder instead:

- `permissions.deny` holds `Edit(~/.claude/hook-bypass/**)`, which stops Write, Edit and NotebookEdit. The hook backs it up for file tools only: it refuses any file path with a component named `hook-bypass`, in any letter case, with `..` read both as the kernel walks it and as tidied text, after resolving its folders and following a last-component link chain, even in a repository with no patterns. It also refuses writes to any hard-linked file, which may be a marker under another name.
**Residual risk:** shell commands are not guarded, so a shell command can write a marker. A session without these settings has no guard at all.

**Use case.** The `commit-commands:clean_gone` skill iterates over `[gone]` branches and calls `git branch -D` on each. Without this bypass, every `clean_gone` invocation hits the block and requires a 3-step chmod-dance workaround. With the bypass, the skill prepends the prefix to its inner `git branch -D` call and runs end-to-end.

**Detection model.** The hook runs in the shell that *receives* the command, not the shell that *executes* it — so the env var on the actual subprocess (`env VAR=1 cmd`) doesn't propagate to the hook's process. The hook must inspect the command STRING itself. This gives a stricter security guarantee: bypass is only honored when the command literally begins with the prefix; you can't trip it accidentally by exporting `CLAUDE_HOOK_ALLOW_BRANCH_DELETE=1` in your shell.

**Logging.** Every bypass invocation emits `BYPASS: branch delete authorized (CLAUDE_HOOK_ALLOW_BRANCH_DELETE=1): <command>` to stderr. Post-hoc transcript review can identify every bypass event.

**Out of scope.** The bypass is scoped to `git branch -D` ONLY. `git push --force`, `git reset --hard`, `rm -rf`, `pkill`, etc. continue to block unconditionally.

**Plugin-cache customization.** The `commit-commands:clean_gone` skill lives in the upstream plugin cache and must be customized to use the env prefix. The customization is documented in `.claude/rules/plugin-cache-customization.md` (installed there by `install.sh claude`; source: [`docs/rules/plugin-cache-customization.md`](../../../docs/rules/plugin-cache-customization.md)), and the bypass itself is covered by [`scripts/test-hooks.sh`](../../../scripts/test-hooks.sh). The auto-mode classifier blocks agent-side edits to upstream plugin files, so the customization is a one-time manual step after merge (re-applied after each plugin upgrade per the rule file's "Re-applying after a plugin upgrade" procedure).

### `protect-sensitive.sh` — marker file

**Mechanism.** Write a list of authorized file paths, relative to the project root, to `~/.claude/hook-bypass/<repo-key>/<branch-key>.txt`. The hook reads the file and allows edits to listed paths.

- `<repo-key>` is the canonical path of the directory Claude Code was opened in (`CLAUDE_PROJECT_DIR`, else the checkout's top level) without its leading `/`, with each `_` written as `_u`, each space as `_w` and each `/` as `__`. Two paths never share a key. A path with any other character outside `[A-Za-z0-9._ /-]` gets no marker.
- `<branch-key>` is the current branch encoded the same way: each `_` as `_u`, then each `/` as `__`. A branch with a character outside `[A-Za-z0-9._/-]` gets no marker.
- `bash .claude/hooks/protect-sensitive.sh --marker-path [project-dir]` prints the path for the current branch.

The hook reads markers only from your home folder, never from the repository, so a pull request cannot supply one. It refuses a marker when the marker or any folder from `~/.claude` down to it is a symlink, is not owned by you, or is spelled differently on disk (another letter case, for example). Write the marker yourself, in your own terminal. The hook does not parse shell commands for marker writes; the settings `install.sh` merges guard the folder instead:

- `permissions.deny` holds `Edit(~/.claude/hook-bypass/**)`, which stops Write, Edit and NotebookEdit. The hook backs it up for file tools only: it refuses any file path with a component named `hook-bypass`, in any letter case, with `..` read both as the kernel walks it and as tidied text, after resolving its folders and following a last-component link chain, even in a repository with no patterns. It also refuses writes to any hard-linked file, which may be a marker under another name.
**Residual risk:** shell commands are not guarded, so a shell command can write a marker. A session without these settings has no guard at all.

**Use case.** When a spec or plan deliberately edits a security-sensitive file (e.g., a key-rotation feature that touches `/e2ee/`), the brainstorming and writing-plans skills prompt the developer to authorize the bypass once for the branch.

**Why a different mechanism than destructive-commands?** `protect-sensitive` blocks per-file edits across the branch's lifetime (many edits, many files); env-var-per-invocation would be repetitive. `destructive-commands` blocks one specific git operation that fires from a known skill loop; marker-file would be unnecessarily heavy.

See the `skills/brainstorming/SKILL.md` and `skills/writing-plans/SKILL.md` files in the **active** superpowers install for the prompt mechanics. Resolve that path from the plugin manifest rather than guessing a version directory — the cache keeps every version ever downloaded, and only one is loaded:

```bash
jq -r '.plugins["superpowers@claude-plugins-official"][].installPath' ~/.claude/plugins/installed_plugins.json
```

If the sections are missing there, the last plugin upgrade wiped them — re-apply per `.claude/rules/plugin-cache-customization.md`.

## Adding a new bypass channel

Before adding a new bypass mechanism to any hook, consider:

1. **Is there an existing channel that fits?** The env-var prefix for command-scoped bypasses; the marker file for branch-scoped edit bypasses. A third mechanism should justify its existence over both.
2. **Is the bypass structurally narrow?** A bypass that allows the entire blocked category for a session is a regression toward "global escape hatch."
3. **Is the bypass auditable?** Every bypass should emit a stderr log line so post-hoc review can find it.
4. **Does the bypass require an explicit, deliberate signal?** Implicit / shell-exported / file-presence-without-write defeats the safety model.

Document any new bypass channel in this README and add a corresponding smoke test under `scripts/test-<hook>-*.sh`.

## Disabling a hook (emergency)

`chmod -x .claude/hooks/<hook>.sh` disables the hook. The `protect-sensitive` hook is the canonical case where this is occasionally needed for ad-hoc edits not covered by the marker file. **The destructive-commands hook should rarely need chmod-disable** — the env-var bypass covers the known friction case.

Always `chmod +x` to re-enable.

## References

- [`config/base.settings.json`](../../../config/base.settings.json) — the wiring `install.sh claude` merges into your `.claude/settings.json`
- [`config/consumer-settings.example.json`](../../../config/consumer-settings.example.json) — fuller worked settings example (timeouts, deny/allow lists, optional third-party hooks)
- [`hooks/hooks.json`](hooks.json) — the same wiring for the marketplace plugin-install route
- `.claude/rules/plugin-cache-customization.md` — upstream plugin modifications (installed by `install.sh claude`; source under [`docs/rules/`](../../../docs/rules/))
- [`../../core-lifecycle/agents/`](../../core-lifecycle/agents/) — agent definitions (some agents have hook-bypass needs documented in their frontmatter)
