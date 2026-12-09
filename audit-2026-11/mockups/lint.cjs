// Design-consistency lint for the .dc.html mockups (static markup only). Rules live in /DESIGN.md.
//   node lint.cjs [dir-with-.dc.html-files]      (exit code 1 when anything is flagged)
// Measures every control, badge and avatar and flags anything that breaks DESIGN.md:
//   1. a control height that is not on the ruler (36 / 44 / 56 / 64 / 80)
//   2. controls in one row that do not share a height
//   3. a control radius other than 10 (a container around a control = inner radius + its inset; the
//      segmented control's inner buttons = 10 - inset; 64px+ transport / play controls are circles)
//   4. a 28px badge whose radius is not 10
//   5. an [data-avatar] that is not concentric with its parent (radius = parent radius - inset), or a
//      96px+ tile that is not a 28% squircle or is nested in a rounded parent
//   6. (rev 3, DESIGN.md section 7) the neobrutalist look: no gradients / blur / ui-rounded, controls have a 0 or 3px border (no
//      1-2px hairlines), shadows have no blur, and every piece of text meets WCAG contrast (4.5, or 3 for large text) against the
//      nearest opaque background it sits on
// Not measured as controls: profile tiles (buttons taller than 100px), underline tabs (radius 0).
const fs = require('fs')
const path = require('path')
const { chromium } = require('playwright')

const DIR = process.argv[2] || path.join(__dirname, 'project')
const RULER = [36, 44, 56, 64, 80]
const CTL_RADIUS = 10
const TRANSPORT = [64, 80]
const BOARDS = fs.readdirSync(DIR).filter((f) => f.endsWith('.dc.html')).sort()

;(async () => {
  const browser = await chromium.launch()
  const page = await browser.newPage({ viewport: { width: 1200, height: 675 } })
  let problems = 0
  for (const f of BOARDS) {
    const src = fs.readFileSync(path.join(DIR, f), 'utf8')
    const inner = (src.match(/<x-dc>([\s\S]*?)<\/x-dc>/) || [, ''])[1].replace(/<helmet>[\s\S]*?<\/helmet>/, '')
    await page.setContent(`<!doctype html><meta charset="utf-8"><style>body{margin:0}button{font-family:inherit}input::placeholder{color:#9A9085;opacity:1}</style>${inner}`)
    const rows = await page.evaluate(() => {
      const out = []
      const parse0 = (c) => { const m = c.match(/rgba?\(([^)]+)\)/); if (!m) return 0; const v = m[1].split(/[ ,\/]+/).filter(Boolean).map(Number); return v.length > 3 ? v[3] : 1 }
      const vis = (el) => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0 }
      const px = (v, r) => (/%$/.test(v) ? (parseFloat(v) / 100) * Math.min(r.width, r.height) : parseFloat(v) || 0)
      const label = (el) => (el.getAttribute('aria-label') || el.value || el.innerText || '').trim().replace(/\s+/g, ' ').slice(0, 24)
      const rec = (el, extra) => { const r = el.getBoundingClientRect(), cs = getComputedStyle(el)
        return Object.assign({ tag: el.tagName.toLowerCase(), label: label(el), x: r.x, y: r.y, w: r.width, h: r.height, right: r.right, bottom: r.bottom, radius: px(cs.borderTopLeftRadius, r) }, extra) }
      document.querySelectorAll('button, input[type=text], [role=status], [role=group]').forEach((el) => {
        if (!vis(el)) return
        const r = el.getBoundingClientRect(), cs = getComputedStyle(el)
        if (el.tagName === 'BUTTON') {
          if (r.height > 100) return                                           // profile tile
          if (parseFloat(cs.borderTopLeftRadius) === 0) return                 // underline tab
          if (el.parentElement.getAttribute('role') === 'group') {             // segmented inner button
            const p = el.parentElement.getBoundingClientRect()
            out.push(rec(el, { kind: 'segInner', off: Math.min(r.x - p.x, r.y - p.y), parentRadius: px(getComputedStyle(el.parentElement).borderTopLeftRadius, p) }))
            return
          }
        }
        if (el.getAttribute('role') === 'status' && Math.round(r.height) === 28) return   // a 28px status badge, measured below
        out.push(rec(el, { kind: 'control' }))
      })
      document.querySelectorAll('a[href]').forEach((el) => { if (vis(el) && el.getBoundingClientRect().height <= 80) out.push(rec(el, { kind: 'control' })) })
      // badges: use layout height (offsetHeight) so a scaled, focused card still counts
      document.querySelectorAll('[style*="height:28px"], [style*="height: 28px"]').forEach((el) => { const cs = getComputedStyle(el), filled = (parse0(cs.backgroundColor) > 0) || parseFloat(cs.borderTopWidth) > 0; if (vis(el) && el.offsetHeight === 28 && filled) out.push(rec(el, { kind: 'badge' })) })   // layout wrappers without a fill or edge are not badges
      document.querySelectorAll('[data-avatar]').forEach((el) => {
        if (!vis(el)) return
        const r = el.getBoundingClientRect(), p = el.parentElement.getBoundingClientRect()
        out.push({ kind: 'avatar', size: Math.round(r.width), radius: px(getComputedStyle(el).borderTopLeftRadius, r), pct: /%/.test(getComputedStyle(el).borderTopLeftRadius),
          parentRadius: px(getComputedStyle(el.parentElement).borderTopLeftRadius, p), off: Math.min(r.x - p.x, r.y - p.y, p.right - r.right, p.bottom - r.bottom) })
      })
      return out
    })
    const controls = rows.filter((r) => r.kind === 'control')
    const bad = []
    controls.forEach((c) => { if (!RULER.includes(Math.round(c.h))) bad.push(`height ${Math.round(c.h * 10) / 10} is off the ruler: ${c.tag} "${c.label}"`) })
    const byRow = {}
    controls.forEach((c) => { const k = Math.round((c.y + c.h / 2) / 6); (byRow[k] = byRow[k] || []).push(c) })
    const contains = (a, b) => a !== b && b.x >= a.x - 0.5 && b.y >= a.y - 0.5 && b.right <= a.right + 0.5 && b.bottom <= a.bottom + 0.5
    Object.values(byRow).forEach((row) => {
      const g = row.filter((c) => !row.some((o) => contains(c, o)))
      const hs = [...new Set(g.map((c) => Math.round(c.h)))]
      if (g.length > 1 && hs.length > 1 && !hs.every((h) => TRANSPORT.includes(h)))
        bad.push(`row mixes heights ${hs.join('/')}: ${g.map((c) => `"${c.label}"(${Math.round(c.h)})`).join(', ')}`)
    })
    controls.forEach((c) => {
      const circle = Math.abs(c.w - c.h) < 1 && c.h >= 64 && Math.abs(c.radius - c.h / 2) < 1      // transport / play: allowed circles
      if (circle) return
      let want = CTL_RADIUS, why = `${CTL_RADIUS}px control radius`
      const kids = controls.filter((o) => contains(c, o))                                           // a container around a control (toast): inner radius + inset
      if (kids.length) { const k = kids[0]; const off = Math.min(k.x - c.x, k.y - c.y); want = k.radius + off; why = `inner radius ${k.radius} + inset ${Math.round(off)}` }
      if (Math.abs(c.radius - want) > 1.5) bad.push(`radius ${Math.round(c.radius * 10) / 10} should be ${want} (${why}): ${c.tag} "${c.label}"`)
    })
    rows.filter((r) => r.kind === 'segInner').forEach((s) => { const want = s.parentRadius - s.off
      if (Math.abs(s.radius - want) > 1.5) bad.push(`segmented inner button radius ${s.radius} should be ${want} (outer ${s.parentRadius} - inset ${Math.round(s.off)}): "${s.label}"`) })
    rows.filter((r) => r.kind === 'badge').forEach((b) => { if (Math.abs(b.radius - CTL_RADIUS) > 1) bad.push(`28px badge radius ${b.radius} should be ${CTL_RADIUS}: ${b.tag} "${b.label}"`) })
    rows.filter((r) => r.kind === 'avatar').forEach((a) => {
      if (a.size >= 96) {
        if (!a.pct || Math.abs(a.radius - a.size * 0.28) > 1.5) bad.push(`avatar tile ${a.size}px should be a 28% squircle (radius ${a.radius})`)
        if (a.parentRadius > 0) bad.push(`avatar tile ${a.size}px is nested in a rounded parent (radius ${a.parentRadius})`)
      } else {
        const want = a.parentRadius - a.off
        if (Math.abs(a.radius - want) > 1.5) bad.push(`avatar ${a.size}px radius ${a.radius} is not concentric: parent radius ${a.parentRadius} - inset ${Math.round(a.off)} = ${want}`)
      }
    })

    // ---- rev 3 look checks -------------------------------------------------------------------------------------------------
    const markup = inner
    ;[[/gradient\(/, 'gradient fill (banned, DESIGN.md 7.7)'], [/backdrop-filter|blur\(/, 'blur / backdrop-filter (banned)'], [/ui-rounded/, 'ui-rounded display stack (banned)'],
      [/[:;"]\s*border(?:-[a-z]+)?\s*:\s*1px\b/, '1px hairline border (banned; outlines are 3px)']].forEach(([re, msg]) => { if (re.test(markup)) bad.push(msg) })
    const look = await page.evaluate(() => {
      const out = [], seen = new Set()
      const parse = (s) => { const m = s.match(/rgba?\(([^)]+)\)/); if (!m) return null; const v = m[1].split(/[ ,\/]+/).filter(Boolean).map(Number); return { r: v[0], g: v[1], b: v[2], a: v.length > 3 ? v[3] : 1 } }
      const over = (f, b) => ({ r: f.r * f.a + b.r * (1 - f.a), g: f.g * f.a + b.g * (1 - f.a), b: f.b * f.a + b.b * (1 - f.a), a: 1 })
      const lum = (c) => { const f = (x) => { x /= 255; return x <= 0.03928 ? x / 12.92 : Math.pow((x + 0.055) / 1.055, 2.4) }; return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b) }
      const ratio = (a, b) => { const x = lum(a), y = lum(b); return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05) }
      const bgOf = (el) => { const layers = []; for (let e = el; e && e.nodeType === 1; e = e.parentElement) { const c = parse(getComputedStyle(e).backgroundColor); if (c && c.a > 0) { layers.push(c); if (c.a >= 0.99) break } } let base = { r: 255, g: 255, b: 255, a: 1 }; for (let i = layers.length - 1; i >= 0; i--) base = over(layers[i], base); return base }
      const hex = (c) => '#' + [c.r, c.g, c.b].map((x) => Math.round(x).toString(16).padStart(2, '0')).join('')
      document.querySelectorAll('body *').forEach((el) => {
        if (el.closest('svg') || el.closest('[aria-hidden=true]')) return
        const cs = getComputedStyle(el), r = el.getBoundingClientRect()
        if (cs.display === 'none' || cs.visibility === 'hidden' || r.width === 0) return
        const label = (el.getAttribute('aria-label') || el.innerText || el.tagName).trim().replace(/\s+/g, ' ').slice(0, 22)
        const isCtl = el.tagName === 'BUTTON' || el.tagName === 'INPUT' || el.getAttribute('role') === 'status'
        if (isCtl && r.height <= 100) { const bw = parseFloat(cs.borderTopWidth); if (bw > 0 && Math.abs(bw - 3) > 0.01) out.push(`control border is ${bw}px, outlines are 3px: ${el.tagName.toLowerCase()} "${label}"`) }
        if (cs.boxShadow && cs.boxShadow !== 'none') { const layers = cs.boxShadow.match(/rgba?\([^)]*\)[^,]*?(?=,\s*rgba?\(|$)/g) || [cs.boxShadow]; layers.forEach((l) => { const nums = l.replace(/rgba?\([^)]*\)/, '').trim().split(/\s+/).map(parseFloat); if (nums.length >= 3 && nums[2] > 0.01) out.push(`shadow with blur ${nums[2]}px (hard shadows only): "${label}"`) }) }
        const hasText = [...el.childNodes].some((n) => n.nodeType === 3 && n.textContent.trim().length)
        if (!hasText) return
        const fg0 = parse(cs.color); if (!fg0) return
        const bg = bgOf(el), fg = over(fg0, bg), cr = ratio(fg, bg)
        const size = parseFloat(cs.fontSize), bold = parseInt(cs.fontWeight, 10) >= 700
        const large = size >= 24 || (size >= 18.66 && bold), need = large ? 3 : 4.5
        const key = label + hex(fg) + hex(bg)
        if (cr + 0.005 < need && !seen.has(key)) { seen.add(key); out.push(`text contrast ${cr.toFixed(2)} < ${need} (${hex(fg)} on ${hex(bg)}, ${size}px): "${label}"`) }
      })
      return out
    })
    look.forEach((m) => bad.push(m))
    const n = (k) => rows.filter((r) => r.kind === k).length
    console.log(`\n== ${f}  (${controls.length} controls, ${n('badge')} badges, ${n('avatar')} avatars)`)
    console.log(bad.length ? bad.map((b) => '   x ' + b).join('\n') : '   ok')
    problems += bad.length
  }
  console.log(`\nTOTAL PROBLEMS: ${problems}`)
  await browser.close()
  process.exit(problems ? 1 : 0)
})()
