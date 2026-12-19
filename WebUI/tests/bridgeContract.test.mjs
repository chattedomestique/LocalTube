// The Swift <-> WebUI wire contract is two hand-kept lists (the Swift enums and
// the TypeScript unions). A name that exists on one side only compiles on both
// and silently does nothing, so this reads both source files and compares the
// names. Plain text matching, no Swift toolchain needed.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

const read = (rel) => readFileSync(fileURLToPath(new URL(rel, import.meta.url)), 'utf8')
const types = read('../src/types.ts')
const swiftMessages = read('../../Sources/LocalTube/Bridge/BridgeMessage.swift')
const swiftEmitters = read('../../Sources/LocalTube/Bridge/BridgeEventEmitter.swift')
const swiftShell = read('../../Sources/LocalTube/App/AppDelegate.swift')

const between = (text, from, to) => {
  const a = text.indexOf(from)
  const b = text.indexOf(to, a)
  assert.ok(a !== -1 && b !== -1, `markers not found: ${from} / ${to}`)
  return text.slice(a, b)
}
const names = (text, re) => new Set([...text.matchAll(re)].map(m => m[1]))

test('every message the page can send is a Swift BridgeMessageType, and the other way round', () => {
  const ts = names(between(types, 'export type BridgeMessage =', '// ─── Navigation'), /\{ type: '([A-Za-z]+)'/g)
  const swift = names(between(swiftMessages, 'enum BridgeMessageType', 'struct BridgeMessage'), /^\s*case ([A-Za-z]+)\s*$/gm)
  assert.ok(ts.size > 40 && swift.size > 40, 'the lists were found')
  assert.deepEqual([...ts].filter(n => !swift.has(n)).sort(), [], 'sent by the page, unknown to Swift')
  assert.deepEqual([...swift].filter(n => !ts.has(n)).sort(), [], 'known to Swift, never typed on the page')
  assert.ok(ts.has('syncAllChannels') && swift.has('syncAllChannels'))
})

test('every event Swift emits is typed on the page', () => {
  const ts = names(between(types, 'export type BridgeEvent =', '// ─── Bridge Messages'), /\{ type: '([A-Za-z]+)'/g)
  const emitted = names(
    swiftEmitters + swiftShell,
    /(?:emit|emitBuilt|send|admit)\(\s*"([A-Za-z]+)"/g,
  )
  assert.ok(emitted.size > 20, 'the emitted names were found')
  assert.deepEqual([...emitted].filter(n => !ts.has(n)).sort(), [], 'emitted by Swift, unknown to the page')
})

test('the dependency status object carries the version key on both sides', () => {
  assert.match(types, /ytDlpVersion\?: string \| null/)
  assert.match(read('../../Sources/LocalTube/Services/DependencyService.swift'), /"ytDlpVersion"/)
})
