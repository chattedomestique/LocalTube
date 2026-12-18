import AppKit
import Foundation
import Sparkle

// MARK: - App Delegate
//
// Owns the AppState and WebWindowController for the lifetime of the process.
// Also builds the macOS main menu (Quit, Settings, Window menu).

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    // MARK: - Owned objects

    // H3 fix: true optionals. Every use goes through a guard so a menu
    // action arriving before applicationDidFinishLaunching can't crash.
    private var appState: AppState?
    private var windowController: WebWindowController?

    // Sparkle updater — must be retained for the lifetime of the app.
    // SUFeedURL in Info.plist tells Sparkle where to find the appcast.
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    // MARK: - OS observers (inputs to the download gate)
    //
    // The gate owns its own boundary/heartbeat timer, but it cannot see the
    // outside world: wake from sleep, clock and time-zone changes, the
    // calendar day rolling over, and volumes coming and going are reported
    // here and forwarded (PLAN §3.1, scheduler-design 4.5). Tokens are kept
    // and removed at terminate.
    private var workspaceObserverTokens: [NSObjectProtocol] = []
    private var systemObserverTokens: [NSObjectProtocol] = []

    /// Foundation's `NSSystemClockDidChangeNotification` ("the system clock was
    /// set"), spelled by its string value so the build does not depend on the
    /// Swift overlay's constant name (swift-corelibs does not mirror it and it
    /// cannot be checked on the Linux build box). If the value were ever wrong
    /// the only cost is that this trigger stays silent: the gate's own 60 s
    /// heartbeat recomputes from the wall clock regardless.
    private static let systemClockDidChange = Notification.Name("NSSystemClockDidChangeNotification")

    // MARK: - Keep-awake
    //
    // While videos are queued and the gate is open or merely waiting for the
    // window, a power assertion keeps the Mac from idle-sleeping through the
    // night (L17). Decision: `KeepAwakePolicy` (pure); mechanism: `PowerActivity`.
    private let keepAwake = PowerActivity.downloads()

    // MARK: - Library folder watch
    //
    // While the library folder is unreachable (external drive unplugged),
    // poll for it every few seconds so the "library unavailable" screen
    // clears itself the moment the drive is back — no relaunch needed.
    // While it IS reachable and work is queued, a slower guard re-checks it so
    // an unplugged drive is noticed even without a volume notification.
    private static let folderPollInterval: TimeInterval = 5
    private static let libraryGuardInterval: TimeInterval = 30
    private var folderPollTimer: Timer?
    private var libraryGuardTimer: Timer?
    /// `startLibraryServices` is not re-entrant (a launch run and a quick
    /// reconnect must not overlap).
    private var libraryServicesRunning = false

    // MARK: - Lifecycle

    nonisolated func applicationWillFinishLaunching(_ notification: Notification) {
        AppLogger.setup()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLogger.info("LocalTube \(AppState.appVersion) launched (PID \(ProcessInfo.processInfo.processIdentifier))")

        // Build app state
        let appState = AppState()
        self.appState = appState

        // Wire download service back-reference, load settings and CONFIGURE
        // THE DOWNLOAD GATE. Until `configure(settings:)` has run the gate
        // fails closed, so nothing below can start a download early.
        bootstrapAppState(appState)

        // Build the macOS main menu
        buildMainMenu()

        // Create the WebView window (wires up bridge + player overlay)
        let windowController = WebWindowController(appState: appState)
        self.windowController = windowController
        // The shell's hook into the emitter's settled queue activity.
        windowController.bridge.emitter.onQueueSettled = { [weak self] in
            self?.updateKeepAwake()
        }

        // Wake / clock / time zone / day change / volume mount observers.
        installSystemObservers()
        startLibraryGuardTimer()

        // Show the window and load the React UI
        windowController.window.makeKeyAndOrderFront(nil)
        windowController.loadWebUI()

        // Async init, in THIS order:
        //   dependencies → tool paths → orphan reaper → library folder →
        //   library → gate.start → library services (legacy failures, verify,
        //   resume, auto-sync).
        // The reaper must finish before anything can spawn, and
        // `resumePendingDownloads` only runs after both the gate is configured
        // (bootstrap) and the library is loaded.
        Task { [weak self] in
            guard let self else { return }
            let emitter = windowController.bridge.emitter

            if appState.settings.checkDepsOnLaunch {
                await appState.dependencyService.checkAll()
                // Stores the status AND tells the gate (missing tools pause
                // downloads; found tools never block).
                appState.applyDependencyStatus(appState.dependencyService.status, checked: true)
            } else {
                // Never checked: "unknown" to the gate, which must not block.
                appState.applyDependencyStatus(DependencyStatus(), checked: false)
            }
            // Resolve yt-dlp/ffprobe through `which` once so non-Homebrew
            // installs work. (Was never called before — the fallback list
            // silently missed pipx/MacPorts installs and downloads hung.)
            await appState.downloadService.resolveToolPaths()

            // Kill yt-dlp/ffmpeg left behind by a crash or force-quit BEFORE
            // anything can start a download on the same `.part` (L2, PS-02).
            // Blocking (≤ ~2.5 s per orphan), so it runs off the main actor.
            let reaped = await Task.detached(priority: .userInitiated) { ProcessReaper.reapOrphans() }.value
            if !reaped.isEmpty {
                AppLogger.info("Launch: reaped \(reaped.count) orphaned download process(es)")
            }

            // Feeds the gate's library input.
            appState.refreshLibraryFolderAvailability()

            await appState.loadLibrary()
            if let err = appState.libraryLoadError {
                AppLogger.error("Library failed to load: \(err)")
            }
            // The gate's boundary/heartbeat timer starts once there is a
            // library to protect; verdicts were already live since configure.
            appState.downloadGate.start()

            // After library is loaded, push full state to the WebView
            emitter.emitStateUpdate(appState)

            if appState.libraryLoadError == nil {
                await self.startLibraryServices(appState: appState, emitter: emitter, syncReason: "launch")
            }
            self.updateKeepAwake()
        }
    }

    /// Everything that needs the library folder, in launch order: classify
    /// pre-taxonomy failures, verify files on disk (healing paths after a
    /// move, adopting finished downloads, re-queueing anything that vanished),
    /// resume downloads left over from the last session, then check every
    /// source channel for new uploads. Skipped — and retried when the folder
    /// comes back — if the folder is unreachable. The gate decides whether
    /// the resumed downloads may actually start; the sync is class B work and
    /// defers itself while a video is being watched.
    private func startLibraryServices(appState: AppState, emitter: BridgeEventEmitter, syncReason: String) async {
        guard !libraryServicesRunning else {
            AppLogger.info("Library services already running — skipping duplicate start (\(syncReason))")
            return
        }
        libraryServicesRunning = true
        defer { libraryServicesRunning = false }

        guard appState.refreshLibraryFolderAvailability() else {
            AppLogger.error("Library folder unavailable at launch: \(appState.settings.downloadFolderPath ?? "<none>")")
            emitter.emitStateUpdate(appState)
            startFolderPolling()
            return
        }
        stopFolderPolling()

        // One-time, idempotent: failures stored before the taxonomy existed
        // get a kind, an attempt count and a schedule instead of retrying blindly.
        appState.downloadService.classifyLegacyFailures()

        if appState.settings.downloadFolderPath != nil {
            let scan = await appState.maintenance.verify(requeueMissing: true)
            emitter.emitLibraryScanCompleted(result: scan)
        }

        await appState.downloadService.resumePendingDownloads()
        emitter.emitStateUpdate(appState)

        await appState.autoSyncSourceChannels(reason: syncReason)
        emitter.emitStateUpdate(appState)
        updateKeepAwake()
    }

    // MARK: - System observers

    private func installSystemObservers() {
        guard workspaceObserverTokens.isEmpty, systemObserverTokens.isEmpty else { return }

        // Wake from sleep: re-evaluate the window, look for a volume that
        // vanished while asleep, and restart downloads whose connections died.
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObserverTokens.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleSystemWake() }
        })
        // A volume came or went: the library folder may have too.
        workspaceObserverTokens.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.recheckLibraryAvailability(reason: "volume mounted") }
        })
        workspaceObserverTokens.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.recheckLibraryAvailability(reason: "volume unmounted") }
        })

        // Clock set, time zone changed, the calendar day rolled over (also
        // delivered once on wake if the Mac slept through midnight): the
        // window boundary moved, so the gate recomputes from the wall clock.
        let triggers: [(Notification.Name, String)] = [
            (Self.systemClockDidChange, "clock change"),
            (.NSSystemTimeZoneDidChange, "time zone change"),
            (.NSCalendarDayChanged, "calendar day change"),
        ]
        for (name, reason) in triggers {
            systemObserverTokens.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.appState?.downloadGate.reevaluate(reason: reason)
                }
            })
        }
    }

    private func removeSystemObservers() {
        for token in workspaceObserverTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceObserverTokens.removeAll()
        for token in systemObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        systemObserverTokens.removeAll()
    }

    /// After sleep: the window may have opened or closed, an external drive
    /// may be gone, and every running download's connection is dead — restart
    /// them now instead of waiting for the 10-minute stall watchdog (L17).
    private func handleSystemWake() {
        guard let appState else { return }
        AppLogger.info("System woke from sleep")
        recheckLibraryAvailability(reason: "wake")
        appState.downloadGate.reevaluate(reason: "wake")
        appState.downloadService.restartActiveDownloadsAfterWake()
        updateKeepAwake()
    }

    // MARK: - Library availability

    /// Re-reads whether the library folder is reachable and reacts to a
    /// change: gone → the gate pauses and kills running downloads (it is fed
    /// by `refreshLibraryFolderAvailability`) and polling starts; back → the
    /// same services as at launch run again. A no-op when nothing changed.
    private func recheckLibraryAvailability(reason: String) {
        guard let appState else { return }
        let wasAvailable = appState.libraryFolderAvailable
        let nowAvailable = appState.refreshLibraryFolderAvailability()
        guard wasAvailable != nowAvailable else { return }
        AppLogger.info("Library folder availability changed (\(reason)): \(nowAvailable ? "reachable" : "gone")")

        let emitter = windowController?.bridge.emitter
        emitter?.emitStateUpdate(appState)
        if nowAvailable {
            AppLogger.info("Library folder is reachable again — resuming")
            Task { [weak self] in
                guard let self, let appState = self.appState,
                      let emitter = self.windowController?.bridge.emitter else { return }
                await self.startLibraryServices(appState: appState, emitter: emitter, syncReason: "library reconnected")
            }
        } else {
            startFolderPolling()
        }
    }

    private func startFolderPolling() {
        guard folderPollTimer == nil else { return }
        folderPollTimer = Timer.scheduledTimer(
            withTimeInterval: Self.folderPollInterval, repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let appState = self.appState else { return }
                self.recheckLibraryAvailability(reason: "folder poll")
                // Something else (the Retry button) may already have noticed
                // the folder is back: nothing left to poll for.
                if appState.libraryFolderAvailable { self.stopFolderPolling() }
            }
        }
    }

    private func stopFolderPolling() {
        folderPollTimer?.invalidate()
        folderPollTimer = nil
    }

    /// Cheap safety net behind the mount/unmount notifications: while videos
    /// are queued, look at the folder every 30 s (one directory stat).
    private func startLibraryGuardTimer() {
        guard libraryGuardTimer == nil else { return }
        libraryGuardTimer = Timer.scheduledTimer(
            withTimeInterval: Self.libraryGuardInterval, repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let appState = self.appState,
                      appState.libraryFolderAvailable,
                      appState.downloadService.pendingCount > 0 else { return }
                self.recheckLibraryAvailability(reason: "periodic check")
            }
        }
    }

    // MARK: - Keep-awake

    private func updateKeepAwake() {
        guard let appState else { return }
        let hold = KeepAwakePolicy.shouldHold(
            state: appState.downloadGate.evaluateNow(),
            pending: appState.downloadService.pendingCount,
            keepAwakeSetting: appState.settings.keepAwakeWhileQueued)
        keepAwake.update(shouldHold: hold, reason: "LocalTube is downloading queued videos")
    }

    nonisolated func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows {
            windowController?.window.makeKeyAndOrderFront(nil)
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Quiet everything that could start work or react to the outside world.
        removeSystemObservers()
        stopFolderPolling()
        libraryGuardTimer?.invalidate()
        libraryGuardTimer = nil
        if let appState {
            appState.downloadGate.onWindowOpened = nil
            appState.onGateVerdictChanged = nil
            // Stops the gate's timer first: a verdict flip during shutdown
            // must not start a download.
            appState.downloadGate.stop()
            // Stop yt-dlp/ffmpeg children and WAIT for them (≤ ~1.5 s). They are
            // not killed automatically when the parent exits; a survivor would
            // keep writing into the library and race the resumed download on the
            // next launch. Videos go back to `queued` with their progress and
            // `.part` kept — nothing is marked failed (L1).
            appState.downloadService.suspendAllForQuit()
        }
        keepAwake.release()
        AppLogger.info("LocalTube terminating")
    }

    // MARK: - Menu Actions

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    @objc private func openSettings() {
        // Only allow settings access from editor mode — tell the WebView to navigate
        guard let wc = windowController else { return }
        wc.bridge.emitter.emit("navigateTo", payload: ["screen": "settings"])
    }

    @objc private func toggleEditorMode() {
        guard let appState, let windowController else { return }
        if appState.appMode == .editor {
            appState.exitEditorMode()
        } else {
            appState.requestEditorMode()
        }
        windowController.bridge.emitter.emitStateUpdate(appState)
    }

    @objc private func verifyLibrary() {
        guard let appState, let windowController else { return }
        // Class B work: never starts while the player is up.
        guard !appState.downloadGate.isPlayerVisible else {
            AppLogger.info("Verify Library (menu) skipped — the player is open")
            return
        }
        let emitter = windowController.bridge.emitter
        emitter.emitLibraryScanStarted()
        Task {
            let result = await appState.maintenance.verify(requeueMissing: true)
            emitter.emitLibraryScanCompleted(result: result)
            emitter.emitStateUpdate(appState)
        }
    }

    @objc private func revealLibraryFolder() {
        guard let appState,
              let path = appState.settings.downloadFolderPath,
              SettingsService.isDirectory(atPath: path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func revealLogs() {
        guard let logs = try? AppSupportDirectory.logsDirectory() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([logs])
    }

    @objc private func showWindow() {
        windowController?.window.makeKeyAndOrderFront(nil)
    }

    // MARK: - Main Menu

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        // ── App menu ─────────────────────────────────────────────────────────
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu

        appMenu.addItem(withTitle: "About LocalTube", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Check for Updates…",
                        action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                        keyEquivalent: "")
            .target = updaterController
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
            .target = self
        appMenu.addItem(.separator())
        let hideItem = appMenu.addItem(withTitle: "Hide LocalTube", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        hideItem.target = NSApp
        let hideOthersItem = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        hideOthersItem.target = NSApp
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
            .target = NSApp
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit LocalTube", action: #selector(quitApp), keyEquivalent: "q")
            .target = self

        // ── Edit menu ────────────────────────────────────────────────────────
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu

        editMenu.addItem(withTitle: "Undo", action: #selector(UndoManager.undo), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: #selector(UndoManager.redo), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut",        action: #selector(NSText.cut(_:)),        keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy",       action: #selector(NSText.copy(_:)),       keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste",      action: #selector(NSText.paste(_:)),      keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)),  keyEquivalent: "a")

        // ── View menu ────────────────────────────────────────────────────────
        let viewMenuItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "View")
        viewMenuItem.submenu = viewMenu

        let editorItem = viewMenu.addItem(withTitle: "Enter Editor Mode", action: #selector(toggleEditorMode), keyEquivalent: "e")
        editorItem.target = self
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]

        // ── Library menu ─────────────────────────────────────────────────────
        let libraryMenuItem = NSMenuItem(title: "Library", action: nil, keyEquivalent: "")
        mainMenu.addItem(libraryMenuItem)
        let libraryMenu = NSMenu(title: "Library")
        libraryMenuItem.submenu = libraryMenu

        libraryMenu.addItem(withTitle: "Verify Library Files", action: #selector(verifyLibrary), keyEquivalent: "")
            .target = self
        libraryMenu.addItem(withTitle: "Reveal Library Folder in Finder", action: #selector(revealLibraryFolder), keyEquivalent: "")
            .target = self
        libraryMenu.addItem(.separator())
        libraryMenu.addItem(withTitle: "Reveal Logs in Finder", action: #selector(revealLogs), keyEquivalent: "")
            .target = self

        // ── Window menu ──────────────────────────────────────────────────────
        let windowMenuItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenuItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.zoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
            .target = NSApp

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Bootstrap

    private func bootstrapAppState(_ appState: AppState) {
        // Wire download service back-reference and the gate → engine hook
        // (`setup()` owns `downloadGate.onStateChange`; the shell only sets
        // `onGateVerdictChanged` / `onWindowOpened`, never replaces it).
        appState.setup()

        // Load persisted settings
        let settings = SettingsService.load()
        appState.settings = settings

        // Determine onboarding / gating state. A configured-but-unreachable
        // folder is NOT onboarding — that's the "library unavailable" state.
        appState.isOnboarding   = settings.downloadFolderPath == nil
        appState.needsPINSetup  = !PINService.hasPIN()
        appState.refreshLibraryFolderAvailability()

        // The gate FAILS CLOSED until it has the schedule: from here on a
        // verdict is real (window / library / watching), and nothing can have
        // started before this line.
        appState.downloadGate.configure(settings: settings)

        // Settings → About → "Check for Updates…" goes through Sparkle's
        // standard updater controller (same as the app-menu item).
        appState.checkForUpdatesHandler = { [weak self] in
            self?.updaterController.checkForUpdates(nil)
        }

        // The download window just OPENED (not the end of a watching or
        // library pause): this is the daily "check for new videos". It
        // replaces the old midnight observer, so the check happens at the
        // start of whatever window the parent configured. `autoSync…` defers
        // itself while a video is being watched.
        appState.downloadGate.onWindowOpened = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let appState = self.appState else { return }
                await appState.autoSyncSourceChannels(reason: "download window opened")
                self.windowController?.bridge.emitter.emitStateUpdate(appState)
            }
        }

        // Every gate verdict change reaches the WebUI (the engine has already
        // reacted: `setup()` calls this after `gateStateDidChange`).
        appState.onGateVerdictChanged = { [weak self] _, _ in
            guard let self, let appState = self.appState else { return }
            self.windowController?.bridge.emitter.emitDownloadGateChanged(appState)
            self.updateKeepAwake()
        }

        // Wire download service event handler → bridge emitter. The emitter
        // maps each event through the pure `DownloadEventPlan`: progress stays
        // a single cheap tick; completion / error / `.paused` refresh just the
        // affected video (coalesced) instead of re-sending the whole library,
        // and `.paused` is never an error and never a toast.
        appState.downloadService.eventHandler = { [weak self] event in
            guard let self, let windowController = self.windowController,
                  let state = self.appState else { return }
            windowController.bridge.emitter.emitDownloadEvent(event, appState: state)
        }

        // Editor timer was removed — admin mode stays open until the
        // parent explicitly exits. See EDITING_MODEL.md.
    }
}
