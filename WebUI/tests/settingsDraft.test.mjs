import { test } from 'node:test'
import assert from 'node:assert/strict'
import { reconcileDraft } from '../src/lib/settingsDraft.ts'

const A = '{"start":1380}'
const B = '{"start":1320}' // the parent's edit
const C = '{"start":60}'

test('an unrelated state refresh (saved values unchanged) never touches the form', () => {
  assert.equal(reconcileDraft(A, A, A), 'keep')
  assert.equal(reconcileDraft(A, A, B), 'keep') // unsaved edit survives
})

test('new saved values replace an untouched form', () => {
  assert.equal(reconcileDraft(A, C, A), 'adopt')
})

test('new saved values never overwrite unsaved edits', () => {
  assert.equal(reconcileDraft(A, C, B), 'keep')
})

test('after Save the saved values equal the draft: nothing to do', () => {
  assert.equal(reconcileDraft(A, B, B), 'keep')
})
