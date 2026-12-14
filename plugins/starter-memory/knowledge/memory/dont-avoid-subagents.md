---
name: dont-avoid-subagents
description: Subagents are a valid tool; rejecting them in one specific situation should never generalize into a pattern of avoiding them
metadata:
  type: feedback
---

When recommending against a subagent-based approach in a specific brainstorming context, be explicit that the rejection is context-specific, not a general preference.

**Why:** Subagents are a high-value tool in Claude Code — parallel reviewer dispatch, isolated exploration without context pollution, independent task execution via the subagent-driven-development skill. Developing a habit of recommending against them would atrophy a genuinely useful capability.

**How to apply:**
- When rejecting a subagent approach, always cite the SPECIFIC reason (file overlap risk, state sharing, coordination cost) and NOT "subagents are too complex."
- Delegate when the work splits into independent pieces named up front — parallel reviewers, separate research paths, independent implementation tasks — and each piece is big enough to repay a subagent's start-up reading; ask for a compact result back.
- Work directly when the pieces share state or files.
