import { test } from 'node:test'
import assert from 'node:assert/strict'
import { GIVE_UP_MS, QUIET_MS, giveUpAfter } from '../src/lib/relocationWatch.ts'

test('a move is never abandoned on a timer, however quiet', () => {
  assert.equal(giveUpAfter('move', false), null)
  assert.equal(giveUpAfter('move', true), null)
})

test('switch and adopt give up only when Swift is not reporting work', () => {
  assert.equal(giveUpAfter('switch', false), GIVE_UP_MS)
  assert.equal(giveUpAfter('adopt', false), GIVE_UP_MS)
  assert.equal(giveUpAfter('switch', true), null)
  assert.equal(giveUpAfter('adopt', true), null)
})

test('the way out appears before the sheet gives up', () => {
  assert.ok(QUIET_MS < GIVE_UP_MS)
})
