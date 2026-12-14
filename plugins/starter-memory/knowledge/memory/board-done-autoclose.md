---
name: board-done-autoclose
description: Projects v2 board Status and issue state sync BOTH ways by default; only Status→Done is destructive (it fires on an open issue) — post comments before the status change
metadata:
  type: project
---

A GitHub Projects v2 board may have an automation rule that auto-closes the linked issue when an item's `Status` field is set to `Done`. Setting Status→Done is therefore a **destructive trigger** — the issue closes immediately, including its visibility in default views.

**Why:** The sync runs in BOTH directions by default — closing an issue with `gh issue close` also sets its board Status to `Done`, with no field mutation (observed on a live board: an issue whose board fields were empty read back `Status=Done` immediately after a bare `gh issue close --reason completed`). What is asymmetric is the DAMAGE, not the sync. Done→close is destructive because it fires against an issue that is still **open**; close→Done only annotates an issue that is already closed. When a Status change fires before a comment can be posted, `gh issue close --comment` becomes a no-op because the issue is already closed.

**How to apply:**
- Never set `Status=Done` for a board item unless the underlying issue is already closed OR you intend to close it. Speculative Done moves auto-close the issue.
- After closing an issue, read the item back BEFORE mutating `Status=Done` — the rule here is conditional, not categorical. GitHub's `Item closed → Done` built-in workflow is enabled by default, so on a board that still has it the board has already set Done and a second write is redundant. But it is a per-project workflow, not a platform guarantee: it can be disabled or edited ([built-in automations](https://docs.github.com/en/issues/planning-and-tracking-with-projects/automating-your-project/using-the-built-in-automations)). If read-back shows Done was NOT applied, set it yourself — leaving a closed item sitting in an active column is worse than a redundant write.
- Do not generalise the direction claim from a single board. Verify by reading the item back (`projectItems.fieldValues`) rather than trusting either the mutation's return or an assumption about which way the sync flows.
- If you want to post an explanatory comment alongside the close, post the comment FIRST (as a standalone `gh issue comment`), then change Status to Done. `gh issue close --comment` will silently no-op if the auto-close has already fired.
- The automation always sets `stateReason=COMPLETED`. If the truth is "not planned / invalidated," the board automation doesn't differentiate — note the semantic mismatch in a comment.
- When recovering from an unintended auto-close: post a comment explaining the reopen, then `gh issue reopen`, then reset Status on the board to the appropriate in-flight value.
