import { test } from 'node:test'
import assert from 'node:assert/strict'
import {
  MAX_URL_LENGTH,
  addVideosToast,
  chunkUrls,
  isAcceptableUrlLength,
  planAddVideos,
  planSummary,
  tooLongSentence,
} from '../src/lib/addVideos.ts'

const ID = 'dQw4w9WgXcQ'
const watch = (id = ID) => `https://www.youtube.com/watch?v=${id}`

/** A watch URL padded with a tracking tail to exactly `n` characters. */
function urlOfLength(n, id = ID) {
  const base = `${watch(id)}&x=`
  return base + 'a'.repeat(n - base.length)
}

test('300 characters is accepted, 301 is not (mirrors Swift BridgeInputLimits)', () => {
  assert.equal(MAX_URL_LENGTH, 300)
  const ok = urlOfLength(300)
  const long = urlOfLength(301)
  assert.equal(ok.length, 300)
  assert.equal(long.length, 301)

  const plan = planAddVideos(`${ok}\n${urlOfLength(301, 'abcdefghijk')}`, [])
  assert.deepEqual(plan.urls, [ok])
  assert.equal(plan.tooLong, 1)
  assert.equal(plan.notYouTube, 0)
})

test('the "https://" added to a bare link counts toward the limit', () => {
  const bare = `youtube.com/watch?v=${ID}&x=` // no scheme: normalizeVideoUrl adds 8 characters
  const line = bare + 'a'.repeat(295 - bare.length) // 295 as pasted, 303 as sent
  assert.equal(line.length, 295)
  const plan = planAddVideos(line, [])
  assert.equal(plan.urls.length, 0)
  assert.equal(plan.tooLong, 1)
})

test('a control character inside the link is refused, one at the edge is trimmed', () => {
  const withTab = `https://www.youtube.com/watch?v=${ID}&t=\t5`
  const plan = planAddVideos(`${withTab}\n   ${watch('abcdefghijk')}\t  `, [])
  assert.deepEqual(plan.urls, [watch('abcdefghijk')])
  assert.equal(plan.tooLong, 1)
  assert.equal(isAcceptableUrlLength('https://a/\u2028b'), false)
  assert.equal(isAcceptableUrlLength('https://a/\u007fb'), false)
  assert.equal(isAcceptableUrlLength('https://a/\u0085'), true) // Swift trims U+0085
})

test('length counts characters the way Swift does, not UTF-16 units', () => {
  // 300 emoji are 600 UTF-16 units but 300 characters: Swift accepts them.
  assert.equal(isAcceptableUrlLength('😀'.repeat(300)), true)
  assert.equal(isAcceptableUrlLength('😀'.repeat(301)), false)
  // A flag is two code points but one character.
  assert.equal(isAcceptableUrlLength('🇩🇪'.repeat(300)), true)
})

test('a refused link does not hide a usable one for the same video', () => {
  const plan = planAddVideos(`${urlOfLength(400)}\n${watch()}`, [])
  assert.deepEqual(plan.urls, [watch()])
  assert.equal(plan.tooLong, 1)
  assert.equal(plan.repeatedInPaste, 0)
})

test('a long copy of a video that is already there is reported as already added', () => {
  const plan = planAddVideos(urlOfLength(400), [ID])
  assert.equal(plan.alreadyInChannel, 1)
  assert.equal(plan.tooLong, 0)
})

test('summary and toast tell the parent about refused links and never count them', () => {
  const plan = planAddVideos(`${watch()}\n${urlOfLength(400, 'abcdefghijk')}\n${urlOfLength(500, 'zzzzzzzzzzz')}`, [])
  assert.equal(plan.urls.length, 1)
  assert.equal(plan.tooLong, 2)
  assert.match(planSummary(plan), /1 new video · 2 links too long to use/)

  const toast = addVideosToast(plan, undefined, new Date())
  assert.match(toast.message, /^Added 1 video\./)
  assert.ok(toast.message.includes('2 links were too long to use.'))
  assert.equal(toast.kind, 'warning')

  const one = planAddVideos(`${watch()}\n${urlOfLength(400, 'abcdefghijk')}`, [])
  assert.ok(addVideosToast(one, undefined, new Date()).message.includes('1 link was too long to use.'))
  assert.equal(tooLongSentence(1), '1 link was too long to use.')
})

test('with nothing refused the toast is unchanged', () => {
  const plan = planAddVideos(watch(), [])
  const toast = addVideosToast(plan, undefined, new Date())
  assert.equal(toast.message, "Added 1 video. They'll download automatically.")
  assert.equal(toast.kind, 'success')
})

test('chunking is unchanged: at most 50 URLs per message', () => {
  const ids = Array.from({ length: 120 }, (_, i) => String(i).padStart(11, 'a'))
  const plan = planAddVideos(ids.map(id => watch(id)).join('\n'), [])
  assert.equal(plan.urls.length, 120)
  assert.deepEqual(chunkUrls(plan.urls).map(c => c.length), [50, 50, 20])
})
