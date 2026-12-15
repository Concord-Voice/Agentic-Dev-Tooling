#!/usr/bin/env bash
# Runs design-panel.js with inert seat stubs and checks its args handling and seat dispatch.
# The panel's line numbers are kept, so V8 coverage of the generated module maps 1:1 onto
# design-panel.js. With DESIGN_PANEL_MODULE_DIR set, the generated module is left there for
# measure-sync-coverage.sh to convert (run under NODE_V8_COVERAGE).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PANEL="$ROOT/plugins/core-lifecycle/workflows/design-panel.js"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
OUT_DIR="${DESIGN_PANEL_MODULE_DIR:-$TMP}"

# The host evaluates `meta` separately and runs the body as an async function. The function
# header shares line 1 with the panel's first line, so no later line moves.
{
  printf 'export default async function (args, agent, phase, parallel, log) { '
  sed '1s/^export const meta/const meta/' "$PANEL"
  printf '\n}\n'
} > "$OUT_DIR/design-panel.mjs"

cat > "$TMP/run.mjs" <<'JS'
import assert from 'node:assert/strict'
const { default: panel } = await import(process.argv[2])
const seats = []
const agent = async (_prompt, seat) => { seats.push(seat.label); return seat.label }
const parallel = (tasks) => Promise.all(tasks.map((task) => task()))
const run = (args) => { seats.length = 0; return panel(args, agent, () => {}, parallel, () => {}) }

// Anything that is not an object names its own type.
for (const [args, got] of [['null', 'null'], [[], 'array'], [5, 'number'], ['"text"', 'string']]) {
  await assert.rejects(run(args), (err) => err.message.endsWith(`— got ${got}`))
}

const base = { issue: 7, brief: 'fixture', inputTrust: 'trusted-project' }
const both = await run({ ...base, backend: true, frontend: true })
assert.deepEqual(seats, ['architect:philosophy', 'system-engineer', 'ui-designer', 'ux-designer', 'frontend-designer', 'architect:synthesis'])
assert.deepEqual([both.technical, both.uiSpec, both.uxSpec, both.handoff], ['system-engineer', 'ui-designer', 'ux-designer', 'frontend-designer'])

const backendOnly = await run(JSON.stringify({ ...base, philosophy: 'given' }))
assert.deepEqual(seats, ['system-engineer', 'architect:synthesis'])
assert.equal(backendOnly.uiSpec, null)
console.log('PASS: design-panel args handling and seat dispatch')
JS
node "$TMP/run.mjs" "$OUT_DIR/design-panel.mjs"
