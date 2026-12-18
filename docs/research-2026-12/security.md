# LocalTube — Security Audit (research, no code changed)

Role: security. Repo `/home/user/LocalTube`, branch `claude/lucid-wozniak-aak0lk`, HEAD `9e425b6`.
Threat model: one non-sandboxed Mac on a TV; viewers are children 3-12 with a remote/keyboard/mouse; the parent is "admin" behind a 4-digit PIN; no remote content is ever loaded; the WebUI is our own bundled React build. Realistic threats, in order: (1) a UI bug or an open admin session lets a child do something destructive; (2) odd/malicious titles, channel names, or typed URLs; (3) supply chain (yt-dlp/ffmpeg install, Sparkle updates, CI signing key); (4) local file exposure. Enterprise threats (multi-user, network attackers, notarization chains) are out of scope and called out as acceptable below.

## 1. Summary

The code is in better shape than a typical hobby app. There are no shell invocations, SQL is parameterized, the Swift to JS path is base64/ASCII-safe, PIN material never crosses the bridge or the logs, `curl | bash` for Homebrew is already gone, and Sparkle EdDSA signing is correctly wired. The real problem is architectural:

**The Swift side of the bridge trusts the WebUI completely.** `LocalTubeBridge.userContentController` (LocalTubeBridge.swift:25-95) dispatches all 50 message types with no check of `appState.appMode` / `isEditing`. Admin gating exists only as "the React UI hides the buttons". That includes `setPIN` (overwrite the PIN with no authentication), `deleteChannel`, `relocateLibrary` (takes an arbitrary path string from JS), and `saveSettings`. The Web Inspector is not enabled in release builds, so exploiting this today needs a UI bug (or a JS injection) rather than devtools. That is exactly the class of failure the owner asked about: "a UI bug can call a destructive action".

Ranked top issues (details in section 4):
1. SEC-01 No Swift-side authorization on any bridge message; `setPIN` resets the PIN unauthenticated.
2. SEC-02 `relocateLibrary` accepts any path from JS (not bound to the native picker result), which can re-point the library root and widen the thumbnail handler's allowed roots.
3. SEC-03 `deleteFiles` removes whatever DB path it is handed (no containment, directories included).
4. SEC-04 `youtubeVideoId` is not validated anywhere (verified on the Linux toolchain: `watch?v=--exec` returns `--exec`, `v=..%2F..%2Fx` returns `../../x`).
5. SEC-06 Admin mode never auto-locks (auto-lock was removed; the setting is dead), so a parent who walks away leaves the TV in full admin.
6. SEC-10/11/12 Release supply chain: Sparkle tools downloaded without a checksum (and the version mismatches the embedded framework), `SUVerifyUpdateBeforeExtraction` missing, the signing key is exposed to every child process of the build step.

Honest assessment for the family-app threat model: PIN strength (4 digits, salted SHA-256, persisted exponential lockout) is sufficient for keeping a 3-12 year old out through the UI; it is not a security boundary against anyone with Terminal access, which no in-app control can fix. The bigger real-world gaps are the open admin session, the native menu bar items that open Finder, and the unauthenticated bridge.

## 2. Method

Read in full: Bridge/* (LocalTubeBridge, BridgeMessage, WebWindowController, ThumbnailURLSchemeHandler, BridgeEventEmitter payloads), PINService, DependencyService, ShellRunner, LibraryPaths, LibraryMaintenanceService (delete/relocate/verify), DownloadService (all yt-dlp/ffprobe argument construction), ChannelSyncService, ChannelResolverService, ChannelBannerService, ThumbnailService, StringExtensions, SettingsService, AppSupportDirectory, DatabaseService (backup/rewrite), AppLogger, AppState (admin mode, remove*), AppDelegate (menus, Sparkle), Scripts/*.sh, .github/workflows/*.yml, version.env, Package.swift/Package.resolved, WebUI index.html / package.json / vite.config.ts, relevant WebUI screens (PINEntry, PINSetup). Grepped the whole tree for `Process()`, `ShellRunner.`, `evaluateJavaScript`, `isInspectable`, `navigationDelegate`, `dangerouslySetInnerHTML`, interpolated SQL, `console.*`.

Executed: a Linux-compiled test of `String.youtubeVideoId` (scratch only) to confirm what the parser accepts; `npm audit` in WebUI (network available); downloaded `Sparkle-2.6.4.tar.xz` to compute a pin digest. Nothing in the repo was modified.

AppKit/WebKit files (LocalTubeBridge, WebWindowController, AppDelegate) could only be reviewed by reading. Anything marked "verify on Mac" depends on WebKit runtime behavior.

## 3. Best practices applied (with sources)

| Practice | Why it matters here | Source |
|---|---|---|
| Treat the WebView as untrusted input: validate and authorize every bridge message on the native side; check sender frame/origin; restrict navigation to the bundled page | A child, a UI bug, or any injected script is the "attacker"; the UI is not a trust boundary | https://developer.apple.com/documentation/webkit/wkscriptmessage (frameInfo), https://developer.apple.com/documentation/webkit/wknavigationdelegate; OWASP Mobile/WebView guidance https://mas.owasp.org/MASTG/ (knowledge for exact test IDs) |
| `WKWebView.isInspectable` defaults to false on macOS 13.3+ SDKs; only set it to true behind `#if DEBUG` | Confirms no inspector in release unless someone adds it | https://webkit.org/blog/13936 , https://developer.apple.com/documentation/webkit/wkwebview/isinspectable |
| Argument arrays stop shell injection, not argument injection. Put untrusted positionals after `--` and validate against an allowlist | yt-dlp has `--exec`, and `--config-locations`-style options that run commands or read files | https://cheatsheetseries.owasp.org/cheatsheets/OS_Command_Injection_Defense_Cheat_Sheet.html ; https://cwe.mitre.org/data/definitions/88.html |
| Sparkle: EdDSA signatures + `SUVerifyUpdateBeforeExtraction` (verify the archive before unpacking; Sparkle 2.7.3+); optionally `SURequireSignedFeed` (2.9+, needs a signed feed) | An update is arbitrary code execution on the family Mac | https://sparkle-project.org/documentation/customization/ |
| Pin and checksum every downloaded build tool; pin third-party Actions by commit SHA; give secrets only to the step that needs them | The signing key is the crown jewel: whoever holds it ships code to the TV | https://docs.github.com/en/actions/security-for-github-actions/security-guides/security-hardening-for-github-actions (knowledge, not fetched) |
| Containment check before any recursive delete (canonicalize, prefix-with-separator, refuse the root, refuse symlinks) | DB paths can be stale or rewritten (relocation) | knowledge (CWE-22 https://cwe.mitre.org/data/definitions/22.html) |
| Rate-limit and persist PIN lockouts; a 4-digit PIN is a UX gate, not cryptography | Matches our threat model; do not over-engineer | NIST SP 800-63B s5.1.1.2 (throttling) https://pages.nist.gov/800-63-3/sp800-63b.html (knowledge) |
| Verify yt-dlp downloads against the release `SHA2-256SUMS` when installing outside Homebrew | Realistic alternative to piping an installer to bash | https://github.com/yt-dlp/yt-dlp/releases (SHA2-256SUMS is published; fetched during this audit) |

## 4. Findings

Severity is by real risk for this threat model, not by theoretical CVSS.

### SEC-01 (High, effort S-M) No Swift-side authorization on the bridge; `setPIN` overwrites the PIN unauthenticated
- Evidence: LocalTubeBridge.swift:25-95 is a flat `switch` over every `BridgeMessageType`; the only precondition per handler is payload shape. `grep appMode|isEditing` shows no handler reads them except the mode-transition handlers (:488-529). Destructive handlers with no gate: `deleteChannel` :580, `deleteVideo` :651, `deleteProfile` :868, `saveSettings` :684, `addChannel` :534, `addVideoURLs` :612, `syncChannel` :707, `uploadChannelBanner` :721, `relocateLibrary` :138, `verifyLibrary` :157, `revealLibraryFolder` :169, `openFolderPicker` :404, `checkForUpdates` :99, `checkDependencies` :779, `retryFailedDownloads` :196. `handleSetPIN` (:468-486) never checks `PINService.hasPIN()` or `appState.needsPINSetup`: any caller replaces the PIN and recovery phrase, then `needsPINSetup=false`.
- Inspector: not enabled (no `isInspectable`/`developerExtras` anywhere; WebWindowController.swift:30-119), so exploitation needs a UI bug or injected script, not devtools. That is why this is High rather than Critical.
- Fix: a pure, Foundation-only policy type plus one guard at the top of the dispatch (section 6, snippet A). Admin = `appMode == .editor || isEditing`. `setPIN` allowed only while `!PINService.hasPIN()`. Rejected messages log type name only and emit a `toast` ("Ask a grown-up") so a stuck UI is diagnosable.
- Also: the new download-schedule/"pause while watching" messages must be added to the admin list, and "is a video being watched" must be Swift-owned state (set by PlayerOverlayController), never accepted from JS.

### SEC-02 (High, effort S) `relocateLibrary` takes any filesystem path from JS
- Evidence: LocalTubeBridge.swift:138-153: `path` comes straight from the payload; the NSOpenPanel result from `chooseLibraryFolder` (:113-136) is not remembered, so nothing ties the relocation to a human choice. `maintenance.relocate` (LibraryMaintenanceService.swift:564-) validates existence/writability only. Consequences of a forged call: `mode:"switch"` or `"adopt"` re-points `downloadFolderPath` and appends the path to `knownLibraryRoots` (AppSettings), which is the allow-list for the thumbnail scheme handler (WebWindowController.swift:36-45) and the base of `deleteFolder` (`root/<channel folder>` is trashed on channel delete, LibraryMaintenanceService.swift:793-831). `mode:"move"` physically moves the whole library to an attacker-chosen directory. Same pattern, lower impact: `openFolderPicker` (:404-437) is reachable from viewer mode and can open a native folder panel at any time.
- Fix: remember the panel result in the bridge (`pendingLibraryPick`) and require `normalize(payload.path) == pendingLibraryPick` (single use). Section 6, snippet B. Gate `openFolderPicker` to onboarding/admin via SEC-01.

### SEC-03 (Medium, effort S) `deleteFiles` deletes DB-supplied paths without containment
- Evidence: LibraryMaintenanceService.swift:766-777: `paths = [video.localFilePath, video.thumbnailPath]`; `for p in paths where fm.fileExists(atPath: p) { Self.remove(p) }`. No check that `p` is under a library root, is a regular file, or is not the root/channel folder. `FileManager.removeItem` on a directory is recursive. Paths come from the DB and are rewritten by relocation (DatabaseService.rewritePathPrefix) and healing (verify), so a stale, mis-healed, or hand-edited row is enough. Line 783 also matches `base.contains(suffix)` (any filename containing `-<8 hex>`), broader than the `hasSuffix` used by verify (:422).
- By contrast `deleteFolder` (:793-831) is well guarded (`isSafeComponent`, shared-name refusal, `isPath(... under:)`, refuses the root).
- Fix: filter `paths` through `LibraryPaths.isPath(p, under: root)` for any known root, require a regular file (`attributesOfItem[.type] == .typeRegular`, not a symlink) and refuse `p == root`. Change `contains(suffix)` to `hasSuffix`. Snippet C.

### SEC-04 (Medium, effort S) `youtubeVideoId` is never validated
- Evidence: StringExtensions.swift:29-46 returns the raw `v=` query value or the last path component. Verified on the Linux toolchain (scratch test):
  `watch?v=--exec` returns `--exec`; `watch?v=..%2F..%2Fx` returns `../../x`; `youtu.be/..` returns `..`; `shorts/ab%2Fcd` returns `ab/cd`; `watch?v=a b` returns `a b`. Entry points with no check: LocalTubeBridge.swift:625 (`addVideoURLs`), AppState.swift:472-479 (sync entries from yt-dlp `%(id)s`), ChannelSyncService.swift:42-53 (only rejects empty/"NA"). Sinks: DownloadService.swift:314 and :483 build `https://www.youtube.com/watch?v=\(id)` (the `https://` prefix prevents a leading `-` flag, good), but :487 uses the id as part of a filesystem path: `thumbsDir/refresh_\(id)`, and yt-dlp creates intermediate directories for `-o` paths, so `id = "x/../../../y"` can write outside the thumbnails folder. It also lets junk ids reach the DB permanently and fail forever at download time.
- Only the admin can add URLs, and sync ids come from YouTube via yt-dlp, so exploitability is low; the cost to fix is minutes.
- Fix: one allowlist (`^[A-Za-z0-9_-]{11}$`) inside `youtubeVideoId`, in `ChannelSyncService.fetchVideoList`, and a defensive guard at the top of `DownloadService.downloadVideo`/`refreshThumbnails`/`fetchVideoTitle` that marks the video `error` ("Invalid video id") instead of launching yt-dlp. Snippet D + linux test.

### SEC-05 (Low, effort S) Channel identifier and raw URLs reach yt-dlp unvalidated (latent `--exec`)
- Evidence: `youtubeChannelId` is stored as typed (LocalTubeBridge.swift:546-557, :601-603) and turned into a URL by `makeChannelURL` (ChannelSyncService.swift:65-73, ChannelBannerService.swift:110-118). Because the result always starts with `https://www.youtube.com/`, a leading `-` cannot become a flag, but `/`, `?`, `#`, spaces are accepted, so an id like `UCx/../playlist?list=...` retargets the sync to any youtube.com path. Separately, `ChannelResolverService.resolve(youtubeURL:)` (:15-24), `fetchVideoURLs(channelURL:)` (:64-70) and `extractChannelId(fromVideoURL:)` (:87-93) pass a raw caller string as the final yt-dlp argument with no `--` and no validation. A string like `--exec "cmd"` would run a shell command. They are only called from the legacy SwiftUI views (Views/Editor/NewChannelFlow.swift:295, :547; AddVideosView.swift:250) that are not hosted by the current AppKit shell (LocalTubeApp uses `WebWindowController` only; no `WindowGroup`/`ContentRootView` reference outside Views/). Dead today, one refactor away from reachable.
- Fix: validate channel ids (`UC[A-Za-z0-9_-]{22}` | `@[A-Za-z0-9._-]{3,30}` | bare handle `[A-Za-z0-9._-]{3,30}`) in `addChannel`/`updateChannel`; require `hasPrefix("https://")` and a youtube host in those three resolver functions; add `--` before the URL argument in every yt-dlp call (yt-dlp uses optparse, which honors `--`: knowledge; test once on the Mac).
- Related hardening: add `--ignore-config` so a stray `~/.config/yt-dlp/config` or `/etc/yt-dlp.conf` cannot inject `--exec`, `--proxy`, or `--download-archive` (also a robustness win). Caveat: this would also drop any user-configured cookies, so confirm the owner uses none (no `--cookies*` flag appears in the repo).

### SEC-06 (Medium, effort S-M) Admin mode never expires
- Evidence: AppState.swift:366-373 documents "The auto-lock timer was removed. Admin mode now stays open until the parent explicitly clicks Exit Admin." `editorAutoLockMinutes` is still stored and edited (AppSettings.swift:49, LocalTubeBridge.swift:686-688, WebUI store.ts:25) but nothing consumes it; the payload field `editorRemainingSeconds` (BridgeEventEmitter.swift:291) is also vestigial. Once SEC-01 is fixed, an open admin session is the remaining way a child reaches destructive actions.
- Fix: a Swift-side idle timer in `AppState` (reset on every admitted admin-only bridge message, and on window deactivation) that calls `exitEditorMode()`/`endEditMode()` and emits `appModeChanged`. Force-exit admin when the player starts. Reuse `editorAutoLockMinutes` (range 1-120 is already validated). Pure logic (`AdminSession.expired(now:lastActivity:limit:)`) can live in the core and be tested on Linux.

### SEC-07 (Medium, policy, effort S) Native menu bar and OS shell are not gated
- Evidence: AppDelegate.swift:222-232 (`revealLibraryFolder`, `revealLogs` open Finder), :292 (full-screen toggle), and the standard Quit/Hide/Cmd-Tab. A child with a mouse or keyboard reaches Finder, and from there the whole user account (Terminal, System Settings, the Trash). No sandbox, no kiosk presentation options (`grep presentationOptions` finds nothing).
- Realistic fix: not in-app. Run the kids' session in a dedicated standard (non-admin) macOS account with Terminal and Screen Time limits, and keep the parent's account separate. In-app, cheap mitigations: guard the two reveal menu items with the admin check and disable the Library menu entries that mutate state while a viewer session is active. Document the dedicated-account setup in README. The app cannot make a single shared login safe against a determined 10-year-old; say so rather than pretend.

### SEC-08 (Medium, effort S) PIN: UI and Swift disagree on length, and there is no KDF; assessment
- Evidence: UI is hard-wired to exactly four digits (PINEntry.tsx:23,51 `slice(0,4)`; PINSetup.tsx:62,77 `.slice(0,4)`), while Swift accepts 4-8 (LocalTubeBridge.swift:444, :470) and stores `lt.pin.length` (PINService.swift:48) that the live UI never uses. If any path ever stores a 5+ digit PIN (SEC-01 lets JS do so) the parent can never enter it (the UI sends only the first four digits). Storage: salted SHA-256 (16 random bytes, PINService.swift:139-149) in UserDefaults, deliberate because Keychain prompts for ad-hoc builds (header comment). Compare is a plain `==` (non-constant-time; irrelevant locally). Lockout is persisted (lt.pin.failedAttempts/lockoutUntil, :20-39) and survives relaunch: 2 free attempts, then 5 s (3-4), 30 s (5-7), 300 s per attempt (8+). Exhausting all 10,000 PINs through the UI costs roughly 100 s + 9,993 x 300 s, about 35 days of continuous guessing (about 17 days on average), which is far beyond any child's patience. Offline: anyone who can read `~/Library/Preferences/com.local.localtube.plist` can brute-force 10^4 hashes instantly, but that person can equally `defaults delete` the keys and reset the PIN. So the PIN is a UI gate, not a security boundary.
- Verdict for a one-machine family app: sufficient. Do not add PBKDF2/Argon2 or Keychain. Do: (a) clamp Swift to the length the UI supports (`pin.count == 4` in both handlers) or, if a longer PIN is wanted later, make PINEntry read `storedPINLength`; (b) cap `failedAttempts` growth (nit); (c) never accept `setPIN` once a PIN exists (SEC-01).

### SEC-09 (Medium, effort S) Recovery phrase is a dead secret and there is no recovery path
- Evidence: `handleSetPIN` generates a 6-word phrase from a 142-word list (about 43 bits; the list is tiny) and stores it in plaintext in UserDefaults (PINService.swift:49,54, LocalTubeBridge.swift:475-477). The live WebUI never shows it (PINSetup.tsx "done" state; no `recovery` string anywhere in WebUI/src), and the only consumers are the unhosted SwiftUI views (PINSetupView, PINRecoveryView, SettingsView). The parent therefore has no way to learn the phrase, and no way to recover from a forgotten PIN except knowing to run `defaults delete`.
- Fix (pick one): (a) remove the phrase entirely and document "Forgot PIN: quit LocalTube, run `defaults delete com.local.localtube lt.pin.hash; defaults delete com.local.localtube lt.pin.salt`; relaunch and set a new PIN. The library is untouched." in README and in the PIN screen footer; or (b) show the phrase once at setup, store only a hash, and add a `recoverPIN` bridge message gated on the phrase with the same lockout. (a) is the right size for a family app.

### SEC-10 (Medium, effort S) Sparkle tooling is downloaded unverified and is out of step with the embedded framework
- Evidence: release.sh:64-72, setup-sparkle.sh:22-29, enable-auto-updates.sh:42-48 `curl -fsSL ...Sparkle-2.6.4.tar.xz`, extract, run. No checksum. `sign_update` is the program that receives the EdDSA private key. The embedded framework is 2.9.1 (Package.resolved) while the tools are 2.6.4 (release.sh:40), and Package.swift allows `from: "2.6.0"`.
- Fix: verify the archive before extracting. Digest computed during this audit from the GitHub release over TLS: `Sparkle-2.6.4.tar.xz sha256 = 50612a06038abc931f16011d7903b8326a362c1074dabccb718404ce8e585f0b` (re-verify independently before committing). Better: move the tools to 2.9.1 and pin that digest (compute it once on the Mac with `shasum -a 256`). Put `SPARKLE_VERSION` and `SPARKLE_SHA256` in one place (version.env) and source it from all three scripts.

### SEC-11 (Low-Medium, effort S) Sparkle Info.plist is missing `SUVerifyUpdateBeforeExtraction`
- Evidence: package_app.sh:65-67 sets `SUFeedURL` (https raw.githubusercontent.com, good), `SUPublicEDKey` (present, good), `SUEnableAutomaticChecks=true`. No `SUVerifyUpdateBeforeExtraction`; Sparkle's default is NO (docs). The resolved Sparkle (2.9.1) supports it (needs 2.7.3+). Because the app is ad-hoc signed, EdDSA is already the only trust anchor, so enabling pre-extraction verification adds no key-loss risk beyond what exists.
- Fix: add `<key>SUVerifyUpdateBeforeExtraction</key><true/>` to the plist heredoc and raise Package.swift to `from: "2.7.3"` (or `2.9.0`). `SURequireSignedFeed` needs a signed appcast, which release.sh's Python template does not produce: skip (acceptable; the enclosure is EdDSA-signed).

### SEC-12 (Low-Medium, effort S-M) CI signing-key handling
- Evidence: release.yml:89-99 passes `SPARKLE_PRIVATE_KEY` as an env var to the whole `Scripts/release.sh`, so `swift build`, SwiftPM plugin/build tools, `package_app.sh`, `curl`, and `python3` all inherit it. Only `sign_update` needs it (release.sh:119-126). Positives: the key is written to a 0600 temp file and deleted (:121-125), never echoed, `release.log` contains no key, `build.yml` runs on `pull_request` (no secrets, not `pull_request_target`). Actions are pinned by tag (`@v4`) not SHA (release.yml:52,65,78,118; build.yml). `persist-credentials: true` with `contents: write` is needed for the push. Anything merged to master runs with the key and ships to the family Mac, so master protection is the real control.
- Fix: in release.sh, capture and unset at the top (`_SIGN_KEY="${SPARKLE_PRIVATE_KEY:-}"; unset SPARKLE_PRIVATE_KEY`) and use `_SIGN_KEY` only in the signing block; add a `trap 'rm -f "$KEY_FILE"' EXIT` so an interrupted run does not leave the key on disk. Pin the four Actions to commit SHAs. Enable branch protection on master (PR required, no force-push). Accept: tag-pinned first-party GitHub actions (acceptable for a one-owner repo, SHA-pinning is better).

### SEC-13 (Low-Medium, effort M) WebView hardening: navigation, CSP, sender check, `allowFileAccessFromFileURLs`
- Evidence: WebWindowController.swift has no `WKNavigationDelegate` and no `WKUIDelegate`; index.html has no CSP. Dropping a file or URL onto the window, or any stray `<a href>`, would navigate the WebView away from the app (the only `<a>`/`window.open` in WebUI/src: none found, so today this is the drag-drop case). Line 94 sets the private KVC key `allowFileAccessFromFileURLs=true` (comment claims it is needed for module scripts). `loadFileURL(..., allowingReadAccessTo:)` limits reads to the WebUI resource directory (:258), which bounds the damage; the bridge also never checks `message.frameInfo`. React escapes all text (no `dangerouslySetInnerHTML`, no `eval`, no `innerHTML` in WebUI/src), and every Swift to JS event is base64+ASCII-JSON (BridgeEventEmitter.swift:27-46), so injection from titles/channel names is not currently possible.
- Fix (verify on Mac): add a navigation delegate that allows only the initial file URL (`decisionHandler(.cancel)` otherwise); in `LocalTubeBridge.userContentController` ignore messages unless `message.frameInfo.isMainFrame && message.frameInfo.request.url?.isFileURL == true`; explicitly set `if #available(macOS 13.3, *) { webView.isInspectable = false }` (belt and braces; or `#if DEBUG` true); try removing `allowFileAccessFromFileURLs` and test a release build (if the page goes blank keep it, the comment says it did). CSP meta via a Vite `transformIndexHtml` hook: `default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: localtube-thumb:; font-src 'self' data:; connect-src 'none'; frame-src 'none'; base-uri 'none'; form-action 'none'`. WebKit's handling of `'self'` for `file:` origins is the risk; test before shipping.

### SEC-14 (Low, effort S) Thumbnail handler: symlinks and `..` substring
- Evidence: ThumbnailURLSchemeHandler.swift:78-93 uses `standardizedFileURL` (does not resolve symlinks) then `LibraryPaths.isPath(... under: root)` (string prefix). A symlink named `x.jpg` inside the library pointing at `/etc/passwd` or any image elsewhere would be served with an image MIME type (needs write access to the library folder, so low risk). `standardized.contains("..")` (:79) also rejects legitimate names such as `Wait...jpg`; ours are UUID-named so harmless today. Extension allow-list and root containment are otherwise correct (the earlier "serve any image" bug is fixed).
- Fix: compare `URL(fileURLWithPath: p).resolvingSymlinksInPath().path` against resolved roots; drop the `contains("..")` substring test (standardization already removes traversal).

### SEC-15 (Low, effort S) Input bounds on bridge payload fields
- Evidence: `emoji`, `icon`, `color` have no length/charset limit (LocalTubeBridge.swift:545, :600, :812-814, :853-863); `addVideoURLs` caps count at 50 (:620) but not URL length; `setProfileChannels`/`reorderPlaylist` arrays are unbounded (:886, :293). An oversized string goes to SQLite and then back through every `stateUpdate`. Unused `BridgeMessage` Decodable and `AnyCodable` (BridgeMessage.swift:71-115) are not on the live path (dispatch uses `[String: Any]`); delete or use them.
- Fix: helper `func str(_ v: Any?, max: Int) -> String?` in the bridge; `emoji.count <= 16`, color matching `^#[0-9A-Fa-f]{6}$|^[a-z-]{1,24}$`, url `count <= 300`, arrays `<= 500`.

### SEC-16 (Low, effort S) Logging
- Evidence: PIN is never logged (LocalTubeBridge.swift:42-47 redacts; PINService logs only wordlist errors; WebUI `console.*` calls are only a timeout warning and an ErrorBoundary). Residual: `AppLogger.error("Bridge: malformed message body: \(message.body)")` (:31) logs the whole body of a malformed message, which could include a PIN if a payload ever arrives without `type`; titles are logged raw (AppLogger.swift:55) so a title containing `\n` can forge log lines; absolute paths and video titles are logged (acceptable: local, 10 MB rotation, see AppLogger.swift:63-75).
- Fix: log `body.keys` only; replace `\n`/`\r` in `message` with a visible escape before writing.

### SEC-17 (Low, effort S) Data minimization in the bridge payload
- Evidence: every `stateUpdate` sends each video's absolute `localFilePath` and `settings.downloadFolderPath` (BridgeEventEmitter.swift:398-405, :423). The UI has no use for the absolute video path. PIN hash, salt, length, and recovery phrase are not sent (verified), which is the important part.
- Fix: drop `localFilePath` from `Video.bridgePayload()` if no WebUI code reads it (grep first).

### SEC-18 (Info/Low) DependencyService and yt-dlp provenance
- `curl | bash` for Homebrew was already removed (DependencyService.swift:56-64, "C3 fix"): `installMissing` now only runs `brew install python3|yt-dlp|ffmpeg` with constant names via an argv array and requires an existing `brew`. This is acceptable and is the recommended design. Residual notes: (a) no yt-dlp freshness check, so a stale yt-dlp (YouTube breaks old versions within weeks) is a reliability problem more than a security one; surface `yt-dlp --version` age in Settings and tell the parent to run `brew upgrade yt-dlp`; (b) if a non-Homebrew install is ever offered, download the single `yt-dlp_macos` file from the release and verify it against `SHA2-256SUMS` from the same release before `chmod +x` (note this only protects against transport corruption, not a compromised release); (c) `resolveBinary` trusts `which` and PATH (ShellRunner.swift:260-280, :293-294 prepends `/opt/homebrew/bin:/usr/local/bin`): fine on a single-user Mac.

### SEC-19 (Info) Entitlements, hardened runtime, ATS, storage
- package_app.sh:175-211: empty entitlements, ad-hoc signing (`--force --sign -`), hardened runtime only on the Developer-ID branch. Not sandboxed, not notarized. For a one-machine family app that is acceptable: integrity of updates rests on EdDSA, and Sparkle-delivered updates carry no quarantine flag. Nit: the inside-out signing loop (package_app.sh:200-204) has a `find` precedence bug (`\( -name ... \) -type d -o -type f` matches every file) and swallows errors with `|| true`; the final `codesign --verify --deep --strict` in CI catches real breakage.
- No `NSAppTransportSecurity` exceptions anywhere, so ATS defaults apply (the only URLSession use is the banner download from a URL yt-dlp returned, ChannelBannerService.swift ~50).
- DB (`~/Library/Application Support/LocalTube/library.sqlite`) and backups use default file permissions inside the user's Library; unencrypted. Acceptable. Settings (incl. PIN hash) live in UserDefaults; Keychain is deliberately unused (see SEC-08).

### SEC-20 (Info) Dependencies
- `npm audit --omit=dev --legacy-peer-deps`: 0 vulnerabilities (shipped runtime = react, react-dom, phosphor icons). Full tree: 22 findings (1 low, 10 moderate, 9 high, 2 critical), all in dev tooling (vite dev server, launch-editor, zod/eslint chain) that is not in the shipped bundle; only matters if `npm run dev` is exposed on a network. Optional: `npm audit fix` / bump vite.
- Swift: single dependency, Sparkle, pinned to revision `066e75a8...` (2.9.1) in Package.resolved; Package.swift range `from: "2.6.0"` (see SEC-11).

## 5. Checked and clean

- No shell: the only `Process()` is ShellRunner.makeProcess (:284-300); every call passes `[String]` args; `which`/`brew` use constant names. No `/bin/sh -c`, `open`, or `osascript`.
- yt-dlp URLs are always constructed as `https://www.youtube.com/...` (DownloadService.swift:314, :483, :523; ChannelSyncService/BannerService), so a leading `-` in an id cannot become a flag in those paths. ffmpeg/ffprobe get absolute paths (`-i /...`), so no option-confusion.
- SQL: all statements use bound parameters (DatabaseService.rewritePathPrefix confirmed; remaining `sqlite3_exec` calls in DatabaseMigrations.swift:84,310 are constant DDL).
- Swift to JS: base64 + ASCII-JSON envelope (BridgeEventEmitter.swift:27-46); no user string is interpolated into JS source. React side has no `dangerouslySetInnerHTML`/`eval`/`innerHTML`.
- No remote content: no `http(s)` fetches in WebUI/src; no `window.open`; WebView loads only `loadFileURL(index.html, allowingReadAccessTo: webui dir)`. Web Inspector not enabled (isInspectable default false).
- UUID parsing is done with `UUID(uuidString:)` and guard-let on every id-bearing handler; enums via `rawValue:` for mode/quality/type; `saveSettings` ignores `downloadFolderPath` (H7) and range-checks auto-lock minutes.
- PIN: validated format at the handler (4-8 digits), lockout persisted and enforced before `verify`, PIN payload redacted from logs, hash/salt/recovery never in bridge payload, legacy plaintext key cleared.
- Deletion: `deleteFolder` is solid (`isSafeComponent`, shared-folder refusal, containment, refuses root; Trash first). `Channel.sanitizedFolderName` strips `..`, `/`, `\` and non-alphanumerics; folder names are unique per channel (L2).
- Thumbnail handler: extension allow-list + root containment (the "serve any image" bug is fixed); percent-encoding round-trip is correct.
- Sparkle: `SUFeedURL` https, `SUPublicEDKey` present and checked against the Keychain key in enable-auto-updates.sh:80-86, EdDSA signature written into appcast, release refuses to write an appcast entry without a signature (release.sh:187-189).
- Private key handling in CI: file mode 600, deleted after use, never printed; `build.yml` uses `pull_request` (no secrets on forked PRs).
- Secrets in repo: `version.env` holds only the public key and a gist id.

## 6. Hardening quick wins (copy-paste level, no Mac needed)

Snippets are design-level; the implementer should place them as indicated and run `Scripts/typecheck-core.sh --test`.

**A. New file `Sources/LocalTube/Bridge/BridgeAuthorization.swift` (Foundation only, testable on Linux)**
```swift
import Foundation

/// Who may send each bridge message. The WebUI is not a trust boundary;
/// this table is enforced on the Swift side before any handler runs.
enum BridgeAuthorization {
    enum Access { case anyone, admin, setupOnly }

    static func access(for t: BridgeMessageType) -> Access {
        switch t {
        // Viewer-safe: navigation, playback, per-profile kid features, auth itself.
        case .getState, .playVideo, .stopPlayer, .validatePIN, .dismissPINEntry,
             .requestEditorMode, .exitEditorMode, .requestEditMode, .endEditMode,
             .setActiveProfile, .toggleFavorite, .setAutoPlaybackMode,
             .createPlaylist, .renamePlaylist, .deletePlaylist, .setActivePlaylist,
             .addToPlaylist, .removeFromPlaylist, .reorderPlaylist, .clearPlaylist,
             .recheckLibraryFolder:
            return .anyone
        case .setPIN, .openFolderPicker:
            return .setupOnly            // only during first-run setup (openFolderPicker also for admin)
        default:
            return .admin                // everything that mutates the library, settings, files, deps, updates
        }
    }

    static func isAllowed(_ t: BridgeMessageType, isAdmin: Bool,
                          needsPINSetup: Bool, isOnboarding: Bool) -> Bool {
        switch access(for: t) {
        case .anyone: return true
        case .admin:  return isAdmin
        case .setupOnly:
            if t == .setPIN { return needsPINSetup }           // never once a PIN exists
            return isOnboarding || isAdmin                     // openFolderPicker
        }
    }
}
```
In `userContentController`, after the `messageType` guard (LocalTubeBridge.swift:38):
```swift
guard let appState else { return }
let isAdmin = appState.appMode == .editor || appState.isEditing
guard BridgeAuthorization.isAllowed(messageType, isAdmin: isAdmin,
        needsPINSetup: appState.needsPINSetup, isOnboarding: appState.isOnboarding) else {
    AppLogger.error("Bridge: \(typeStr) rejected (admin required)")
    emitter.emitToast("Ask a grown-up to do that.", kind: "warning")
    return
}
```
Verify before shipping: which messages the inline edit layer sends (all channel/profile/video messages are covered by `isEditing`). Add the new schedule/pause-related messages as `.admin`. Add `Scripts/linux-tests/BridgeAuthorizationTests.swift`: viewer cannot `deleteChannel`/`saveSettings`/`relocateLibrary`/`setPIN` (with PIN set); can `playVideo`/`toggleFavorite`; admin can; `setPIN` allowed only when `needsPINSetup`.

**B. Bind relocation to the native picker (LocalTubeBridge.swift)**
```swift
private var pendingLibraryPick: String?   // set where the panel result is analysed (:132 and :423)
// in picker callbacks:  self.pendingLibraryPick = LibraryPaths.normalize(url.path)
// in handleRelocateLibrary after the mode parse:
guard LibraryPaths.normalize(path) == pendingLibraryPick else {
    AppLogger.error("Bridge: relocateLibrary rejected — path was not chosen in the picker"); return }
pendingLibraryPick = nil
```

**C. Containment in `LibraryMaintenanceService.deleteFiles` (:766)**
```swift
let roots = knownRoots + [rootFolder].compactMap { $0 }       // pass from AppState.settings.knownLibraryRoots
func deletable(_ p: String) -> Bool {
    guard let r = LibraryPaths.root(of: p, among: roots), LibraryPaths.normalize(p) != LibraryPaths.normalize(r) else { return false }
    let a = try? FileManager.default.attributesOfItem(atPath: p)
    return (a?[.type] as? FileAttributeType) == .typeRegular       // not a directory, not a symlink
}
let paths = [video.localFilePath, video.thumbnailPath].filter { !$0.isEmpty && deletable($0) }
// and: guard base.hasSuffix(suffix) || name.contains(suffix + ".")
```
(Update the `removeVideo` call at AppState.swift:327 to pass `settings.knownLibraryRoots`.)

**D. Video-id and channel-id allowlists (StringExtensions.swift; pure)**
```swift
extension String {
    static func isValidYouTubeVideoId(_ s: String) -> Bool {
        s.utf8.count == 11 && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }
    }
    static func isValidYouTubeChannelRef(_ s: String) -> Bool {
        s.range(of: #"^(UC[A-Za-z0-9_-]{22}|@?[A-Za-z0-9._-]{3,30})$"#, options: .regularExpression) != nil
    }
}
// youtubeVideoId: wrap both return paths so only isValidYouTubeVideoId(candidate) is returned, else nil.
```
Call `isValidYouTubeVideoId` in `ChannelSyncService.fetchVideoList` (:42) and at the top of `DownloadService.downloadVideo`/`refreshThumbnails`/`fetchVideoTitle` (fail the download with "Invalid video id"). Call `isValidYouTubeChannelRef` in `handleAddChannel`/`handleUpdateChannel`. Add Linux tests with the six inputs verified in SEC-04.

**E. yt-dlp arguments**: add `"--ignore-config"` (owner confirms no yt-dlp.conf reliance) and put `"--"` immediately before the URL operand in DownloadService.swift:320-333, :489-497, :524-531, ChannelSyncService.swift:29-34, ChannelResolverService.swift:18-24,64-70,87-93, ChannelBannerService.swift:33-39.

**F. Release hardening**: Scripts/release.sh: checksum the Sparkle tools (`echo "<sha256>  $f" | shasum -a 256 -c -` before `tar`), same in setup-sparkle.sh and enable-auto-updates.sh, one `SPARKLE_VERSION/SPARKLE_SHA256` in version.env; scope the private key (`_SIGN_KEY`/`unset`); `trap` cleanup; package_app.sh plist add `SUVerifyUpdateBeforeExtraction`; Package.swift `from: "2.7.3"`; pin Actions by SHA; enable branch protection on master.

**G. PIN**: clamp `pin.count == 4` in both handlers (until the UI supports more); remove or implement the recovery phrase (SEC-09); print the `defaults delete` recovery command in README/PIN screen.

**H. Admin session**: idle timer + force exit on player start (SEC-06).

## 7. Recommendations (what the implementers should do, in order)

| Pri | ID | Title | Files / functions |
|---|---|---|---|
| P0 | R1 | Swift-side bridge authorization (SEC-01) | new Bridge/BridgeAuthorization.swift; LocalTubeBridge.swift `userContentController` (:25-47); `handleSetPIN` (:468); tests in Scripts/linux-tests/ |
| P0 | R2 | Bind `relocateLibrary` to picker result (SEC-02) | LocalTubeBridge.swift `handleChooseLibraryFolder` :113, `handleOpenFolderPicker` :404, `handleRelocateLibrary` :138 |
| P0 | R3 | Contain deletes (SEC-03) | LibraryMaintenanceService.deleteFiles :766; AppState.removeVideo :321-328 |
| P0 | R4 | Validate ids at entry and before launching yt-dlp (SEC-04/05) | StringExtensions.swift :29-54; ChannelSyncService :42; AppState.swift :472-479; DownloadService downloadVideo/refreshThumbnails/fetchVideoTitle; LocalTubeBridge addChannel/updateChannel |
| P1 | R5 | Admin idle auto-lock and force-exit on playback (SEC-06) | AppState.swift :366-408; PlayerOverlayController.show; reuse `editorAutoLockMinutes`; new pure `AdminSession` type in core |
| P1 | R6 | `--ignore-config`, `--` in every yt-dlp call (SEC-05) | DownloadService.swift:320,489,524; ChannelSyncService:29; ChannelResolverService:18,64,87; ChannelBannerService:33 |
| P1 | R7 | Release supply chain (SEC-10/11/12) | Scripts/release.sh:40-72,119-126; setup-sparkle.sh; enable-auto-updates.sh; package_app.sh:65-67; Package.swift; .github/workflows/release.yml |
| P1 | R8 | WebView hardening: nav delegate, frameInfo check, explicit `isInspectable=false` (SEC-13) | WebWindowController.swift; LocalTubeBridge.swift:25 |
| P1 | R9 | PIN consistency and recovery (SEC-08/09) | LocalTubeBridge.swift:442-486; PINService.swift; README |
| P2 | R10 | CSP meta via Vite `transformIndexHtml` (verify on Mac) | WebUI/vite.config.ts; WebUI/index.html |
| P2 | R11 | Thumbnail handler symlink resolution (SEC-14) | ThumbnailURLSchemeHandler.swift:70-94 |
| P2 | R12 | Payload field bounds (SEC-15), log hygiene (SEC-16), payload minimization (SEC-17) | LocalTubeBridge handlers; AppLogger.swift:53; BridgeEventEmitter.swift:398 |
| P2 | R13 | Document dedicated kids' macOS account; guard Reveal menu items (SEC-07) | README; AppDelegate.swift:222-232 |

Interplay with the download-gating work: the "downloads only 23:00-04:00" window and "pause while watching" must be enforced in Swift (DownloadService/AppState), the "watching" flag must be set by PlayerOverlayController and not accepted from JS, and any message that edits the window (`saveSettings` fields, or a new message) must be admin-only and validate hours as integers 0-23. A child must not be able to turn the pause off by sending a message.
