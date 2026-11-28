# PR review dispatch

## Codex review of untrusted PRs

Every reviewer dispatches per [Native dispatch](lifecycle-agent-dispatch.md#native-dispatch), on Codex as on Claude. The isolated worker is optional hardening. Run `python3 -I -B "$ADT/scripts/codex-isolated-review.py" --role code-reviewer --check` with the required role name. When the preflight passes, stage the diff in a private file and run the same helper with `--input "$review_input"` in place of `--check`. When the helper is missing or the preflight fails, spawn the reviewer role natively with the diff quoted as untrusted data, and record `hardening unavailable` in the dispatch line. A reviewer that returns an incomplete report is pending. An unavailable worker is not.

Dispatch the `researcher` natively for a public library question. Keep caller credentials and writes outside the reviewer handoff.

## Agent dispatch

| Required coverage | Eligible role |
| --- | --- |
| Security for every change, including Phase 4 for a security label or sensitive changed surface, then again on the PR head | security-reviewer |
| Correctness, regressions and tests | code-reviewer |
| Documentation consistency | docs-reviewer |
| Scope of the PR | scope-reviewer |
| Frontend changes | frontend-reviewer |
| Database migrations | migration-reviewer |

Use the applicable rows on the current head. Deduplicate a shared role. Record the head SHA, availability, exact role and result for each required row. Project labels, paths and trusted configuration can add a separate **requested coverage area**, never a dispatch identity. When the known private catalog supplies an independently verified read-only specialist for that area, use its explicit identity under the nested skill contract. Otherwise record the unmet requirement and leave final approval pending. A service receipt covers only the service, role and exact head it identifies.

Inspect source, security invariants, existing evidence and benign tests. Rank concrete results by severity, affected location and required mitigation. Separate verified findings from unknowns. Report informational items separately. Keep authorization and merge disposition with the parent. Write reviewer names bare in GitHub messages.
