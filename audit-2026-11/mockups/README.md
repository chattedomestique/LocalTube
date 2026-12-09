# LocalTube proposed GUI mockups

Source of the design canvas ("LocalTube — Proposed GUI Mockups"). Eight artboards at 1200 x 675 px, which is
exactly a 1920 x 1080 TV at the proposed `pageZoom` 1.6, drawn with the 1x tokens from `/DESIGN.md` (controls are 10 px rounded rectangles).

| File | Screen |
|---|---|
| `Main.dc.html` | Who's watching? |
| `Library.dc.html` | Library |
| `Channel.dc.html` | Channel |
| `Player.dc.html` | Player controls on a bright frame |
| `PlayerError.dc.html` | Video can't play |
| `Setup.dc.html` | First run: get downloads ready |
| `AddChannel.dc.html` | Add a channel |
| `Editing.dc.html` | Editing: idle prompt and undo |

`project/canvas.json` is the canvas index (artboard positions). The `.dc.html` files are design-canvas
components: they load a `support.js` runtime that the canvas supplies, so they are not standalone pages.
Thumbnails are gradients; the "Nunito" font stands in for SF Rounded (`ui-rounded` on a Mac).

## Consistency check

```bash
node audit-2026-11/mockups/lint.cjs audit-2026-11/mockups/project
```

Needs Playwright. Measures every control, 28 px badge and `data-avatar` element and fails on anything that breaks
`/DESIGN.md`: heights off the ruler (36/44/56/64/80), controls in a row with different heights, a control radius other
than 10 (a container around a control = inner radius + inset), a badge radius other than 10, and avatars that are not
concentric with their parent (small avatars 6 px; 96 px+ tiles must be 28% squircles, standalone). Exit code 1 on any
problem.

## Art-direction exploration (Library screen, three looks) — A was chosen

The sizing rules in `DESIGN.md` (height ruler, 10 px control radius, concentric nesting) are unchanged. These three boards only change the *skin*, using drawn illustration scenes instead of gradients:

| Board | Direction | Fonts | Focus cue |
|---|---|---|---|
| `LibraryA.dc.html` | Sticker book: dark chalk-green wall, ink outlines, hard offset shadows, rotated stickers | Bagel Fat One, Atkinson Hyperlegible Next | chalk ring + 4% lift |
| `LibraryB.dc.html` | Tape shelf: light wall, black deck, paper labels, LCD readout, physical red key | Gochi Hand, Share Tech Mono, Atkinson Hyperlegible Next | double ring + lifted tape |
| `LibraryC.dc.html` | Cubby wall: mustard wall, ink dividers, flat shapes, mixed-size cubbies, 62 px display type | Gabarito, Lexend | white ring, no scale |

All three share one set of seven SVG scene symbols (`s-bus`, `s-train`, `s-rainbow`, `s-sun`, `s-tree`, `s-notes`, `s-planet`) recoloured through CSS variables. `previews/` holds flat PNG renders. These boards have not been run through `lint.cjs`; run it once a direction is chosen and applied to all screens.

**Result (2026-12-09):** direction A was chosen and all eight screens (`Main`, `Library`, `Channel`, `Player`, `PlayerError`, `Setup`, `AddChannel`, `Editing`) use it. The rules are `DESIGN.md` §7; the shared drawn scenes are `scenes.svgblock` (12 symbols; boards add their own characters and icons in the same recipe). `LibraryB` and `LibraryC` stay as reference only and are not linted. `lint.cjs` now also checks the §7 look (no gradients or blur, 3 px outlines, hard shadows, WCAG text contrast); all eight screens pass:

```bash
node audit-2026-11/mockups/lint.cjs audit-2026-11/mockups/project   # A/B/C trial boards are expected to flag; copy the eight screens to a temp dir to lint them alone
```
