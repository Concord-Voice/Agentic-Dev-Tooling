---
name: shell-command-paths
description: When giving shell commands for the user to copy-paste, use plain-text paths only; chat-renderer auto-links survive copy-paste and break zsh
metadata:
  type: feedback
---

When providing shell commands for the user to copy-paste, every path inside the command must be plain text — even inside a fenced code block. Do NOT include markdown-link syntax like `[file.sh](http://file.sh)` in the command itself.

**Why:** A chat renderer can auto-link a path such as `protect-sensitive.sh` into `[protect-sensitive.sh](http://protect-sensitive.sh)`. Pasted into zsh, `(http:...)` reads as the `:h` filename modifier and fails with `unknown file attribute: h`, so the user has to retype the command.

**How to apply:**
- Inside a `bash` or `shell` fenced code block, write paths as bare strings: `chmod +x .claude/hooks/protect-sensitive.sh`
- If a path needs to be clickable elsewhere in the response (e.g., in prose explanations), keep that markdown-link reference OUTSIDE the code block
- The output-style instruction "format file references as markdown links so the user can click to open them" applies to PROSE, not to runnable commands
- Quick check before sending: would copy-pasting this command verbatim into a real shell work? If `[`, `]`, `(`, `)` appear anywhere on a path, no — fix before sending
- Same caution applies to `chmod`, `git`, `cd`, `rm`, `cp`, `mv`, `cat`, anywhere a literal path is consumed
