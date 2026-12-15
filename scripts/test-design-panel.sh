#!/usr/bin/env bash
# Runs design-panel.js with inert seat stubs and checks its args handling and seat dispatch.
# The panel's line numbers are kept, so V8 coverage of the generated module maps 1:1 onto
# design-panel.js. With DESIGN_PANEL_LCOV set, that coverage is written there as lcov for
# measure-sync-coverage.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PANEL="$ROOT/plugins/core-lifecycle/workflows/design-panel.js"
# Physical path: V8 reports the module by its resolved file URL (macOS /var is a symlink).
TMP="$(cd "$(mktemp -d)" && pwd -P)"; trap 'rm -rf "$TMP"' EXIT

# The host evaluates `meta` separately and runs the body as an async function. The function
# header shares line 1 with the panel's first line, so no later line moves.
{
  printf 'export default async function (args, agent, phase, parallel, log) { '
  sed '1s/^export const meta/const meta/' "$PANEL"
  printf '\n}\n'
} > "$TMP/design-panel.mjs"

cat > "$TMP/run.mjs" <<'JS'
import assert from 'node:assert/strict'
import { readFileSync, writeFileSync } from 'node:fs'
import { Session } from 'node:inspector/promises'
import { pathToFileURL } from 'node:url'

const [modulePath, lcovPath] = process.argv.slice(2)
const session = new Session()
session.connect()
await session.post('Profiler.enable')
await session.post('Profiler.startPreciseCoverage', { callCount: true, detailed: true })
const { default: panel } = await import(pathToFileURL(modulePath).href)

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

if (lcovPath) {
  // Each line takes the count of the innermost V8 range holding its first non-blank
  // character. JS string offsets are UTF-16 units, as V8 reports them. Blank and comment
  // lines are not lines to cover; the wrapper's closing line is dropped.
  const { result } = await session.post('Profiler.takePreciseCoverage')
  const script = result.find((s) => s.url === pathToFileURL(modulePath).href)
  assert.ok(script, 'no coverage for the panel module')
  const ranges = script.functions.flatMap((fn) => fn.ranges)
  const lines = readFileSync(modulePath, 'utf8').split('\n').slice(0, -2)
  const out = ['SF:plugins/core-lifecycle/workflows/design-panel.js']
  let offset = 0
  let hit = 0
  lines.forEach((line, i) => {
    const code = line.trimStart()
    if (code && !/^(\/\/|\/\*|\*)/.test(code)) {
      const at = offset + line.length - code.length
      const inner = ranges.filter((r) => r.startOffset <= at && at < r.endOffset)
        .reduce((a, b) => (b.endOffset - b.startOffset < a.endOffset - a.startOffset ? b : a))
      out.push(`DA:${i + 1},${inner.count}`)
      if (inner.count) hit++
    }
    offset += line.length + 1
  })
  out.push(`LF:${out.length - 1}`, `LH:${hit}`, 'end_of_record')
  writeFileSync(lcovPath, out.join('\n') + '\n')
}
JS
node "$TMP/run.mjs" "$TMP/design-panel.mjs" "${DESIGN_PANEL_LCOV:-}"
