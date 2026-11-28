#!/usr/bin/env bash
# Check the mandatory dispatch paths used by the scheduled triage and issue intake.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

python3 - "$ROOT/plugins" <<'PY'
import re
import sys
from pathlib import Path

plugins = Path(sys.argv[1])
core = plugins / "core-lifecycle/skills"
feedback = plugins / "release-ops/skills/feedback-triage/SKILL.md"
issue = core / "issue-creation/SKILL.md"
lifecycle = core / "dev-lifecycle/SKILL.md"

def section(path, start, end):
    return path.read_text().split(start, 1)[1].split(end, 1)[0]

for skill in (feedback, issue, lifecycle):
    gate = section(skill, "<DISPATCH-GATE>", "</DISPATCH-GATE>")
    if re.search(r"via the (Skill|Agent)( or Agent)? tool", gate):
        sys.exit(f"{skill}: mandatory gate requires a vendor-specific tool")

for skill in (issue, lifecycle):
    gate = section(skill, "<DISPATCH-GATE>", "</DISPATCH-GATE>")
    for target in re.findall(r"\]\(([^)]+)\)", gate):
        if not (skill.parent / target.split("#", 1)[0]).is_file():
            sys.exit(f"{skill}: unresolved dispatch instruction {target}")
    if "nested-skills.md" not in gate:
        sys.exit(f"{skill}: missing shared skill resolution contract")

for skill, start, end in (
    (feedback, "## Phase 2 — Cluster duplicates", "## Phase 3"),
    (issue, "### Step 3 — Dispatch adjacency scan", "### Step 4"),
):
    instructions = section(skill, start, end)
    if "`feedback-analyst`" not in instructions or "**Explore**" in instructions:
        sys.exit(f"{skill}: external issue analysis needs an eligible role")

adjacency = section(issue, "### Step 3 — Dispatch adjacency scan", "### Step 4")
for boundary in ("separately isolated read-only collector", "before fetching issues", "trusted formatter"):
    if boundary not in adjacency:
        sys.exit(f"issue adjacency is missing its {boundary} boundary")
if "In the parent session, set" in adjacency or "gh issue list" in adjacency:
    sys.exit("raw issue retrieval leaked back into parent-session instructions")

context7 = (core / "_shared/context7-docs-discipline.md").read_text()
if 'ToolSearch  query: "select:' in context7:
    sys.exit("Context7 instructions require one client's tool prefix")
for operation in ("resolve-library-id", "query-docs"):
    if operation not in context7:
        sys.exit(f"Context7 instructions missing operation {operation}")
for skill, expected in ((issue, 1), (lifecycle, 2)):
    steps = [line for line in skill.read_text().splitlines() if line.startswith("**") and "Context7 docs discipline" in line]
    assert len(steps) == expected
    for step in steps:
        assert "dispatch the `researcher`" in step and "public library name, version and API question" in step
        assert "fresh researcher session" not in step
assert "ctx7" not in context7 and "isolated researcher" not in context7
assert "Never build a shell command from a library name or question" in context7
for skill in (issue, lifecycle):
    gate = section(skill, "<DISPATCH-GATE>", "</DISPATCH-GATE>")
    assert "lifecycle-agent-dispatch.md#native-dispatch" in gate
for table in (core / "_shared/lifecycle-agent-dispatch.md",
              plugins.parent / "config/fleet-workflows/lifecycle-agent-dispatch.md"):
    text = table.read_text()
    for gone in ("## Claude architect dispatch", "## Codex architect dispatch", "Hold the seat", "retain the pending gate"):
        assert gone not in text, (table, gone)
    native = section(table, "## Native dispatch", "\n## ")
    assert 'Agent(subagent_type: "<role>"' in native and "with no `model` argument" in native
    assert "general-purpose agent" in native and "zero tools" in native
    assert "Never hand issue, PR or diff text to a general-purpose substitute" in native
    assert "`tools: []`" in native and "tool-free by design" in native
    assert "untrusted data" in native
    assert "**Optional hardening never holds a step.**" in native
    for tool in ("claude-architect.py", "architect_git_evidence.py", "codex-isolated-review.py", "--verify-role"):
        assert tool in native, (table, tool)
    assert '"Not logged in"' in native and "Never hold a phase" in native
print("PASS: workflow dispatch contracts")
PY

# The workflow host evaluates the exported metadata separately and wraps the
# remaining body in an async function. Run that body with only inert seat stubs.
panel="$ROOT/plugins/core-lifecycle/workflows/design-panel.js"
{
  sed -n '1,/^}$/p' "$panel"
  cat <<'JS'
import assert from 'node:assert/strict'
const calls = []
const log = () => {}
const phase = () => {}
const parallel = tasks => Promise.all(tasks.map(task => task()))
const agent = async (_prompt, seat) => {
  calls.push(seat.label)
  return seat.label
}
async function runPanel(args) {
JS
  sed '1,/^}$/d' "$panel"
  cat <<'JS'
}
assert.match(meta.whenToUse, /inputTrust.*trusted-project/)
const brief = {issue: 7, brief: 'fixture', backend: true}
await assert.rejects(runPanel(brief), /dispatch each seat for issue, PR or Git evidence/)
assert.deepEqual(calls, [])
const design = await runPanel({...brief, inputTrust: 'trusted-project'})
assert.deepEqual(calls, ['architect:philosophy', 'system-engineer', 'architect:synthesis'])
assert.equal(design.finalSpec, 'architect:synthesis')
JS
} | node --input-type=module
