---
name: review-discovery-vs-execution
description: Separate review DISCOVERY from EXECUTION; in interactive mode present the findings table and WAIT for approval before applying fixes; dispatch a docs reviewer if docs changed
metadata:
  type: feedback
---

When running a PR review pass, two disciplines apply:

**1. Every finding gets one of three dispositions, defended in writing.**
- **Fixed** in this PR (the default).
- **Rejected-with-reason**: the finding is wrong for this code, with evidence (rule path, test, measurement).
- **Companion-PR-now**: the fix is disproportionate for this PR, so it is opened now and lands before or with it, with explicit developer approval.

There are no deferrals and no follow-up issues. "Out of scope", "preexisting" and "we can do it later" are not rejections.

**2. In interactive mode, the reconciliation table is a checkpoint, not a checklist.**
After building the full triage table:
- Present every action with its written reason
- Then **STOP**
- Do not start editing files
- Write "Reply with go-ahead or per-row corrections" and wait for the developer's explicit approval

In the automated lifecycle modes, follow the dev-lifecycle mode matrix: apply the non-conflict fixes and surface only the conflicts.

**Why:** The developer is the final judge on which findings are fixed, rejected or moved to a companion PR. Mixing discovery and execution hides rationalizations and scope misjudgments until after they land.

**Docs reviewer:** if any documentation files were changed in the PR, dispatch a dedicated docs-reviewer agent as part of the review pass. Do not skip it on the assumption that doc changes are low-risk.

**How to apply:** Run the review subagents. Build the complete triage table with the reason for each row in the Notes column. In interactive mode, present it and wait; do not run a single Edit or Write until the developer approves the table.
