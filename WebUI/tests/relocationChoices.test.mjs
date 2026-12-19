import { test } from 'node:test'
import assert from 'node:assert/strict'
import { relocationChoices } from '../src/lib/relocationChoices.ts'

const analysis = (over = {}) => ({
  canMove: true,
  canAdopt: true,
  writable: true,
  freeBytes: 500,
  libraryBytes: 100,
  ...over,
})

test('an admin session with everything in order can use all three choices', () => {
  const c = relocationChoices(analysis(), true)
  assert.deepEqual(c.move, { shown: true, enabled: true })
  assert.deepEqual(c.adopt, { shown: true, enabled: true })
  assert.deepEqual(c.switchOnly, { shown: true, enabled: true })
  assert.equal(c.currentUnreachable, false)
  assert.equal(c.spaceOk, true)
})

test('an unreachable current folder disables Move but not the recoveries', () => {
  const c = relocationChoices(analysis({ currentRootReachable: false }), true)
  assert.equal(c.currentUnreachable, true)
  assert.equal(c.move.shown, true)
  assert.equal(c.move.enabled, false)
  assert.equal(c.adopt.enabled, true)
  assert.equal(c.switchOnly.enabled, true)
})

test('an older Swift build that sends no flag is treated as reachable', () => {
  assert.equal(relocationChoices(analysis(), true).currentUnreachable, false)
  assert.equal(relocationChoices(analysis({ currentRootReachable: true }), true).move.enabled, true)
  assert.equal(relocationChoices(analysis({ currentRootReachable: undefined }), true).move.enabled, true)
})

test('without an admin session only the safe adopt choice is offered', () => {
  const c = relocationChoices(analysis(), false)
  assert.equal(c.move.shown, false)
  assert.equal(c.move.enabled, false)
  assert.equal(c.switchOnly.shown, false)
  assert.equal(c.switchOnly.enabled, false)
  assert.deepEqual(c.adopt, { shown: true, enabled: true })
  assert.equal(relocationChoices(analysis({ canAdopt: false }), false).adopt.enabled, false)
})

test('Move needs room, and unknown sizes do not block it', () => {
  assert.equal(relocationChoices(analysis({ freeBytes: 50, libraryBytes: 100 }), true).move.enabled, false)
  assert.equal(relocationChoices(analysis({ freeBytes: 50, libraryBytes: 100 }), true).spaceOk, false)
  assert.equal(relocationChoices(analysis({ freeBytes: 0, libraryBytes: 100 }), true).move.enabled, true)
  assert.equal(relocationChoices(analysis({ freeBytes: 50, libraryBytes: 0 }), true).move.enabled, true)
  assert.equal(relocationChoices(analysis({ canMove: false }), true).move.enabled, false)
})

test('a folder that cannot be written to cannot take new downloads', () => {
  assert.equal(relocationChoices(analysis({ writable: false }), true).switchOnly.enabled, false)
  assert.equal(relocationChoices(analysis({ writable: false }), true).adopt.enabled, true)
})
