# Claude Code sandbox

`config/base.settings.json` turns on the Claude Code Bash sandbox, and `install.sh` merges the block into each project's `.claude/settings.json`. The sandbox confines shell commands and their child processes. It does not confine hooks, MCP servers or the file tools; those are governed by `permissions`. Claude Code's own documentation says the sandbox is not a security boundary. Treat it as one layer under the permission rules and hooks.

## What a project gets

| Setting | Value | Why |
|---|---|---|
| `enabled` | `true` | Shell commands run in the sandbox. |
| `allowUnsandboxedCommands` | `true` | A command the sandbox blocks may retry with `dangerouslyDisableSandbox`, which goes through the normal permission prompt. The sandbox keeps `.git/config` and `.git/hooks` read-only and no `allowWrite` entry lifts that, so without a retry an agent cannot set an upstream, add a remote or run `git config`. See the residual risks. |
| `filesystem.denyWrite` | `~/.claude/hook-bypass` | The hook-bypass marker folder. The sandbox enforces this for every sandboxed command and its children. |
| `filesystem.allowWrite` | `/tmp`, `/private/tmp`, the npm content cache (`~/.npm/_cacache`), the Electron download cache, the pre-commit store, the Go module and build caches and the golangci-lint cache, at their macOS and Linux default paths | Test suites write to hard-coded `/tmp` paths, and installs, builds and `pre-commit` write to these caches. Not listed: `~/.claude`, `~/.local`, `~/go/bin`, shell startup files, and caches of programs that later run with no integrity check (the `npx` cache, the Gradle wrapper and daemon, Playwright browsers, CocoaPods). |
| `filesystem.allowRead` | `./.env.example` | Claude Code applies `Read(...)` deny rules inside the sandbox too. A project that denies every `.env.*` file would otherwise hide its committed example from `detect-secrets` and `docker compose --env-file`. |
| `enableWeakerNetworkIsolation` | `true` | On macOS, `gh`, Go and other tools that verify TLS through the system trust service fail without it, and `gh` reads its keyring token through the same service. |
| `network.allowLocalBinding` | `true` | Tests start servers on localhost and connect to local Postgres, Redis and NATS. |
| `network.allowedDomains` | GitHub, the npm, Go and PyPI package hosts, Electron downloads, SonarCloud, Semgrep | The hosts that routine installs, builds, `pre-commit`, `git` and `gh` reach. Other hosts are refused. In auto mode a refused host goes to the classifier. A repository that builds with Gradle, CocoaPods or Playwright adds its hosts and caches in its own settings. |

Arrays merge across settings scopes. Your user settings add to these lists. `install.sh` adds missing entries to a project's own lists and never changes a project's own scalar values. A project that sets `sandbox.enabled: false` keeps it.

Not set: `strictAllowlist`. It is honored only in user or managed settings, and when on it ignores the project's `allowedDomains` and the per-command domains that auto mode approves. A project cannot rely on it.

The test in `scripts/test-install.sh` fails if the shipped block gains any key it does not list (so an excluded command, a Unix socket or a new switch that weakens the sandbox fails until reviewed), an `allowRead` entry other than `./.env.example`, or an `allowWrite` entry under `~/.claude`, `~/.local`, `~/go/bin`, `/usr`, `/opt`, `~/.gradle`, the `npx` cache, Playwright or CocoaPods, or all of `~/.npm`.

## What stays in user settings

Some needs depend on one machine. Put them in `~/.claude/settings.json`, never in a shipped file:

```json
{
  "sandbox": {
    "enabled": true,
    "allowUnsandboxedCommands": true,
    "filesystem": {
      "allowWrite": ["<real path of any symlinked scratch volume>", "<output of: getconf DARWIN_USER_TEMP_DIR>", "<home>/.docker/buildx", "<parent folder of your checkouts>"]
    },
    "network": {
      "allowUnixSockets": ["<path of the Docker socket>", "<sandbox TMPDIR, for example /private/tmp/claude-<uid>>", "<parent folder of your checkouts>"]
    }
  }
}
```

- **`enabled` and `allowUnsandboxedCommands` in user settings** cover sessions opened outside an installed project.
- **`allowWrite` takes real paths.** An entry that passes through a symlink does not match. Enter the target and the sandbox allows writes through the link.
- **`DARWIN_USER_TEMP_DIR`.** macOS `mktemp -d` with no template writes there, not to the sandbox `TMPDIR`.
- **Sandbox `TMPDIR` socket.** Tests that create Unix sockets under the temp folder need it.
- **Checkouts folder.** A linked worktree keeps its index and refs in the main checkout's `.git/worktrees/<name>`. When the session starts in the worktree, that folder is outside it, so `git commit` fails with `index.lock: Operation not permitted` unless the parent folder of your checkouts is writable. Claude Code still protects `.git/hooks` and `.git/config` inside it.
- **Checkouts socket.** `git` with `core.fsmonitor` talks to its daemon over a socket inside `.git`. Without this entry, `git status` and hooks that call it fail in linked worktrees.
- **Docker socket.** `docker`, `docker compose` and test scripts that call them need the socket, and `docker buildx` writes its state under `~/.docker/buildx`. Allow only that folder: the rest of `~/.docker` holds the client configuration and credential helper settings. See the residual risks.

Never allow sockets under all of `/tmp`. SSH control masters and other privileged sockets live there. If such a folder sits under an allowed path, add it to `denyWrite` too.

## Exclusions and ask rules

The shipped settings exclude no command. If a machine needs one, exclude only the narrow command, and pair every subcommand that changes state with a `permissions.ask` rule. Ask rules prompt even in auto mode. An exclusion applies only when the whole call is that command. `cd x && cmd`, redirections, pipes and subshells keep the call sandboxed. An excluded command runs with no sandbox at all. A chained call runs the excluded tool inside the sandbox, where it can fail quietly: a tool that cannot reach its own socket may report a false state and still exit 0. Make each excluded tool exit non-zero when the sandbox refuses its socket or connection, and run it on its own.

Example, for an SSH helper that needs its control socket and raw TCP:

```json
{
  "sandbox": { "excludedCommands": ["sshhelper *"] },
  "permissions": {
    "allow": ["Bash(sshhelper status)", "Bash(sshhelper logs *)"],
    "ask": ["Bash(sshhelper run *)", "Bash(sshhelper shell *)", "Bash(sshhelper start *)", "Bash(sshhelper end *)"]
  }
}
```

For the Docker socket, ask before the commands that take host mounts or run code in a container:

```json
{ "permissions": { "ask": ["Bash(docker run *)", "Bash(docker create *)", "Bash(docker exec *)", "Bash(docker cp *)", "Bash(docker compose run *)", "Bash(docker compose exec *)"] } }
```

## Residual risks

- **Docker.** The daemon runs outside the sandbox. A container started through the socket can mount and write any folder that Docker Desktop shares, including `~/.claude`. The ask rules catch direct calls but not a script that calls `docker`. Limit Docker Desktop file sharing to your checkouts and scratch folders. A repository's own `.claude` and `.git/hooks` stay reachable through Docker.
- **Network exfiltration.** `github.com` and the package hosts accept uploads. `enableWeakerNetworkIsolation` opens the macOS trust service. Local binding lets a command reach any local service that listens on TCP.
- **Retry outside the sandbox.** A blocked command can rerun with `dangerouslyDisableSandbox`, where `denyWrite` does not apply, so the sandbox alone no longer stops a marker write. The retry needs a permission prompt or the auto-mode check, and the `Edit` deny rule and the destructive-command hooks still apply.
- **Outside the sandbox.** Hooks, MCP servers, excluded commands and the file tools. The file tools are governed by `permissions.deny`.
- **Code that runs later outside the sandbox.** The sandbox stops a command from writing a marker itself, not from leaving code that you run later without the sandbox. The working tree is always writable: `node_modules`, virtual environments, build output and the repository's own scripts all run unsandboxed when you work in your own terminal, and the `auto-format` hook runs the project's own formatter outside the sandbox. The allowed caches are the same kind of channel across repositories. npm checks `_cacache` content against the lockfile integrity. The pre-commit store, the Electron cache and the Go build cache are not checked again when they are read, and `go mod verify` checks the module cache only on request. They stay shared because separate sandbox copies cost several gigabytes each and add no new kind of channel beyond the working tree. Review what a session changed before you run it outside the sandbox.
- **Protected names.** The sandbox refuses writes to names such as `.gitmodules`, `.bashrc` and `.vscode/` anywhere, even inside `node_modules`. A `node_modules` tree installed outside the sandbox can then fail a sandboxed `npm ci` that has to delete such a file. Delete `node_modules` and install again in the sandbox.
- **No pseudo-terminal.** A sandboxed command cannot open a pty (`out of pty devices`). Tests that drive an interactive prompt through one should check that a pty opens and report a skip when it does not, rather than pass a check that expects failure.
- **Nested sandboxes.** macOS refuses a nested Seatbelt profile. Tools that start their own `sandbox-exec` (for example `scripts/architect_git_evidence.py`) fail closed in a sandboxed shell; their tests then check that path instead.
