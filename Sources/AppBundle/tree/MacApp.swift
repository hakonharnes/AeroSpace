import AppKit
import Common

// Potential alternative implementation
// https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md
// (only available since #macos14)
final class MacApp: AbstractApp {
    /*conforms*/ let pid: Int32
    /*conforms*/ let rawAppBundleId: String?
    let appId: KnownBundleId?
    let nsApp: NSRunningApplication
    private let axApp: ThreadGuardedValue<AXUIElement>
    private let appAxSubscriptions: ThreadGuardedValue<[AxSubscription]> // keep subscriptions in memory
    private let windows: ThreadGuardedValue<[UInt32: AxWindow]> = .init([:])
    private var windowsCount = 0
    var lastFocusedNativeWindowOpaqueId: OpaqueWindowId? = nil
    private var thread: Thread?
    private var setFrameJobs: [OpaqueWindowId: RunLoopJob] = [:]
    /// Skip the remaining windows of the app on quit, see withWindowForTermination
    private var isUnresponsiveDuringTermination = false
    /// How long the app takes to process a frame change (3 AX calls). Written from the AX thread, read from main
    let frameChangeLatencyMs = LatencyEma()
    /// Opaque ids of windows that are known to have native tabs. See nonidempotentNativeTabSwapHeuristic
    private var nativeTabGroupIds: Set<OpaqueWindowId> = []
    private var windowIdMapping = BiDictionary<OpaqueWindowId, UInt32>()
    private var shownAgainWindowCenterer: ShownAgainWindowCenterer? = nil
    @MainActor private static var focusJob: RunLoopJob? = nil

    // NSRunningApplication.localizedName is a LaunchServices round trip (~0.2ms). The tray menu asks the name of the
    // app of every window in every session, including the read-only queries of status bars
    private var cachedName: String? = nil
    /*conforms*/ var name: String? {
        if let cachedName { return cachedName }
        cachedName = nsApp.localizedName // nil while the app is launching
        return cachedName
    }
    /*conforms*/ var execPath: String? { nsApp.executableURL?.path }
    /*conforms*/ var bundlePath: String? { nsApp.bundleURL?.path }

    // todo think if it's possible to integrate this global mutable state to https://github.com/nikitabobko/AeroSpace/issues/1215
    //      and make deinitialization automatic in deinit
    @MainActor static var allAppsMap: [pid_t: MacApp] = [:]
    @MainActor private static var wipPids: [pid_t: AwaitableOneTimeBroadcastLatch] = [:]

    private init(
        _ nsApp: NSRunningApplication,
        _ axApp: AXUIElement,
        _ axSubscriptions: [AxSubscription],
        _ thread: Thread,
    ) {
        self.nsApp = nsApp
        self.axApp = .init(axApp)
        self.pid = nsApp.resolvedPid
        self.rawAppBundleId = nsApp.bundleIdentifier
        self.appId = nsApp.bundleIdentifier.flatMap { KnownBundleId.init(rawValue: $0) }
        assert(!axSubscriptions.isEmpty)
        self.appAxSubscriptions = .init(axSubscriptions)
        self.thread = thread
    }

    @MainActor @discardableResult static func getOrRegister(_ nsApp: NSRunningApplication) async throws -> MacApp? {
        // Don't perceive any of the lock screen windows as real windows
        // Otherwise, false positive ax notifications might trigger that lead to gcWindows
        if nsApp.bundleIdentifier == lockScreenAppBundleId { return nil }
        let pid = nsApp.resolvedPid
        // AX requests crash if you send them to yourself
        if pid == myPid { return nil }
        // Unknown pid (see resolvedPid). All such apps would share the same allAppsMap entry
        if pid <= 0 { return nil }

        if let existing = allAppsMap[pid] { return existing }
        try checkCancellation(.cancellable)
        if let wip = wipPids[pid] {
            try await wip.await(.cancellable)
            return allAppsMap[pid]
        }
        let wip = AwaitableOneTimeBroadcastLatch()
        wipPids[pid] = wip

        let thread = Thread {
            $axTaskLocalAppThreadToken.withValue(AxAppThreadToken(pid: pid, idForDebug: nsApp.idForDebug)) {
                let axApp = AXUIElementCreateApplication(pid)
                let handlers: HandlerToNotifKeyMapping = unsafe [
                    (refreshObs, [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification] + (experimentalNativeTabs ? [kAXMainWindowChangedNotification] : [])),
                ]
                let job = RunLoopJob(.cancellable)
                let subscriptions = (try? unsafe AxSubscription.bulkSubscribe(nsApp, axApp, job, handlers)) ?? []
                let isGood = !subscriptions.isEmpty
                let app = isGood ? MacApp(nsApp, axApp, subscriptions, Thread.current) : nil

                let appAxSubscriptionsThreadGuarded = app?.appAxSubscriptions
                let windowsThreadGuarded = app?.windows
                let axAppThreadGuarded = app?.axApp

                Task.startUnstructured { @MainActor in
                    allAppsMap[pid] = app
                    wipPids[pid] = nil
                    await wip.signalToAll()
                }
                if isGood {
                    CFRunLoopRun()

                    // Destroy AX objects in reverse order of their creation
                    appAxSubscriptionsThreadGuarded?.destroy()
                    windowsThreadGuarded?.destroy()
                    axAppThreadGuarded?.destroy()
                }
            }
        }
        thread.name = "AxAppThread \(nsApp.idForDebug)"
        thread.start()

        try await wip.await(.cancellable)
        return allAppsMap[pid]
    }

    func nativeWindowId(of windowId: OpaqueWindowId) -> UInt32? { experimentalNativeTabs ? windowIdMapping.forward[windowId] : UInt32.init(windowId.rawId) }

    func opaqueWindowId(of nativeWindowId: UInt32) -> OpaqueWindowId? { experimentalNativeTabs ? windowIdMapping.backward[nativeWindowId] : OpaqueWindowId(UInt64(nativeWindowId)) }

    func hasNativeTabs(_ windowId: OpaqueWindowId) -> Bool { nativeTabGroupIds.contains(windowId) }

    @MainActor private func getOrRegisterOpaqueWindowId(_ nativeWindowId: UInt32) -> OpaqueWindowId {
        if !experimentalNativeTabs { return OpaqueWindowId(UInt64(nativeWindowId)) }
        if let existing = windowIdMapping.backward[nativeWindowId] { return existing }
        // The window was managed by the previous AeroSpace instance. Keep its id, see persistedLayout.swift
        let windowId = takePersistedOpaqueWindowId(nativeWindowId, pid: pid) ?? OpaqueWindowId.nextUniqId()
        windowIdMapping.put(windowId, nativeWindowId)
        return windowId
    }

    func closeAndUnregisterAxWindow(_ windowId: OpaqueWindowId) {
        if serverArgs.isReadOnly { return }
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        guard let nativeWindowId = self.nativeWindowId(of: windowId) else { return }
        _ = withWindowAsync(windowId, .cancellable) { [windows] window, job in
            guard let closeButton = window.getIndividual(Ax.closeButtonAttr).valueOrNil else { return }
            if AXUIElementPerformAction(closeButton.cast, kAXPressAction as CFString) == .success {
                windows.threadGuarded.removeValue(forKey: nativeWindowId)
            }
        }
    }

    func getAxSize(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> CGSize? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.sizeAttr).valueOrNil
        }
    }

    // todo merge together with detectNewWindows
    func getFocusedWindow(_ cm: CancellationMode) async throws -> Window? {
        let nativeWindowId = try await thread?.runInLoop(cm) { [nsApp, axApp, windows] job in
            try axApp.threadGuarded.getIndividual(Ax.focusedWindowAttr).valueOrNil
                .flatMap { try windows.threadGuarded.getOrRegisterAxWindow(windowId: $0.windowId, $0.ax.cast, nsApp, job) }?
                .windowId
        }
        guard let nativeWindowId else { return nil }
        return try await MacWindow.getOrRegister(windowId: getOrRegisterOpaqueWindowId(nativeWindowId), macApp: self)
    }

    /// The macOS window id of the app's focused window. Unlike getFocusedWindow, the window isn't registered.
    /// It's the native id on purpose: the window might be unknown to AeroSpace yet (no OpaqueWindowId)
    func getAxFocusedNativeWindowId(_ cm: CancellationMode) async throws -> UInt32? {
        try await thread?.runInLoop(cm) { [axApp] job in
            axApp.threadGuarded.getIndividual(Ax.focusedWindowAttr).valueOrNil?.windowId
        }
    }

    /// The window that holds Secure Input: the one with a focused password field (AXSecureTextField), or, if no field
    /// reports focus (AppKit reports it only for the key window), the only window that has a password field at all.
    /// Best effort: web content is exposed only by some apps (WebKit and Chromium do), and the search has a budget
    @MainActor func getWindowWithSecureTextField(_ cm: CancellationMode) async throws -> OpaqueWindowId? {
        guard let thread else { return nil }
        let nativeWindowId = try await thread.runInLoop(cm) { [windows] (job) -> UInt32? in
            let deadline = DispatchTime.now().uptimeNanoseconds + 300_000_000
            var windowsWithField: [UInt32] = []
            for (windowId, window) in windows.threadGuarded {
                var queue: [AXUIElement] = [window.ax]
                var head = 0
                var hasField = false
                while head < queue.count && head < 5000 && DispatchTime.now().uptimeNanoseconds < deadline {
                    try job.checkCancellation()
                    let element = queue[head]
                    head += 1
                    if element.getIndividual(Ax.subroleAttr).valueOrNil == kAXSecureTextFieldSubrole {
                        if element.getIndividual(Ax.focusedAttr).valueOrNil == true { return windowId }
                        hasField = true
                    }
                    queue += element.getIndividual(Ax.childrenAttr).valueOrNil ?? []
                }
                if hasField { windowsWithField.append(windowId) }
            }
            return windowsWithField.count == 1 ? windowsWithField.first : nil
        }
        return nativeWindowId.flatMap { opaqueWindowId(of: $0) }
    }

    @MainActor func nativeFocus(_ windowId: OpaqueWindowId) {
        if serverArgs.isReadOnly { return }
        onNativeFocusRequested(windowId)
        MacApp.focusJob?.cancel()
        // Performance optimization. If possible avoid doing AX requests
        // (important for apps which are slow at responding even such basic AX requests. E.g. Godot)
        // Beware of the macOS bug: https://github.com/nikitabobko/AeroSpace/issues/101
        if (!NSScreen.screensHaveSeparateSpaces || globalUnsortedMonitorInfos.count == 1) &&
            (lastFocusedNativeWindowOpaqueId == windowId || windowsCount == 1)
        {
            if #available(macOS 14, *) {
                nsApp.activate()
            } else {
                // Deprecated since #macos14
                nsApp.activate(options: .activateIgnoringOtherApps)
            }
        } else {
            MacApp.focusJob = withWindowAsync(windowId, .cancellable) { [nsApp] window, job in
                // Raise firstly to make sure that by the time we activate the app, the window would be already on top
                window.set(Ax.isMainAttr, true)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                if #available(macOS 14, *) {
                    nsApp.activate()
                } else {
                    // Deprecated since #macos14
                    nsApp.activate(options: .activateIgnoringOtherApps)
                }
            }
        }
    }

    /// - Parameter isHidingInCorner: macOS is allowed to put the window higher than requested, see isPositionConstrainedByMacOs
    func setAxFrame(_ windowId: OpaqueWindowId, _ topLeft: Point?, _ size: CGSize?, isHidingInCorner: Bool = false) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        guard let nativeWindowId = self.nativeWindowId(of: windowId) else { return }
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { [axApp, frameChangeLatencyMs] window, job in
            let appliedFrames = AppliedFrames.ofCurrentThread
            // Every refresh session re-layouts all the windows. Most of the time, nothing changes.
            // Skipping redundant writes saves AX round trips (that's a lot for apps that are slow at answering AX
            // requests), and the apps don't need to process no-op frame changes
            guard let sizeToWrite = try appliedFrames.plan(nativeWindowId, window, topLeft, size, isHidingInCorner: isHidingInCorner, job) else { return }
            let knownSize = size ?? appliedFrames.knownSize(nativeWindowId)
            let currentRect = appliedFrames.knownRect(nativeWindowId)
            appliedFrames.forget(nativeWindowId) // The job might be cancelled in the middle
            let t0 = DispatchTime.now().uptimeNanoseconds
            try disableAnimations(app: axApp.threadGuarded, appliedFrames, job) {
                try setFrame(window, topLeft, sizeToWrite.size, current: currentRect, job)
            }
            frameChangeLatencyMs.record(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            appliedFrames.remember(nativeWindowId, topLeft, size, knownSize: knownSize, isHidingInCorner: isHidingInCorner)
        }
    }

    /// - Parameter args: how on-window-detected centered the window. nil if it must not be centered when it's shown again
    @MainActor func onCenteredWindowDeath(_ windowId: OpaqueWindowId, _ args: CenterFloatingCmdArgs?) {
        guard thread != nil, let nativeWindowId = windowIdMapping.forward[windowId] else { return }
        if args != nil && shownAgainWindowCenterer == nil { shownAgainWindowCenterer = .start(nsApp) }
        shownAgainWindowCenterer?.onWindowDeath(nativeWindowId, args)
    }

    func setAxFrameForTermination(_ windowId: OpaqueWindowId, _ topLeft: Point?, _ size: CGSize?) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        _ = withWindowForTermination(windowId) { [axApp] window, nativeWindowId, job -> Void? in
            AppliedFrames.ofCurrentThread.forget(nativeWindowId)
            try disableAnimations(app: axApp.threadGuarded, AppliedFrames.ofCurrentThread, job) {
                try setFrame(window, topLeft, size, job)
            }
            return ()
        }
    }

    /// Calls `onDone` (on an arbitrary thread) once all the AX jobs submitted to the app so far are done
    func submitBarrier(_ onDone: @Sendable @escaping () -> ()) {
        if let thread {
            thread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { _ in onDone() }
        } else {
            onDone()
        }
    }

    func getAxWindowsCount(_ cm: CancellationMode) async throws -> Int? {
        try await thread?.runInLoop(cm) { [axApp] job in
            axApp.threadGuarded.getIndividual(Ax.windowsAttr).valueOrNil?.count
        }
    }

    func getAxRect(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Rect? {
        try await withWindow(windowId, cm) { window, _ in
            AppBundle::getAxRect(window: window)
        }
    }

    func getAxRectForTermination(_ windowId: OpaqueWindowId) -> Rect? {
        withWindowForTermination(windowId) { window, _, _ in
            AppBundle::getAxRect(window: window)
        }
    }

    private func withWindowForTermination<T>(
        _ windowId: OpaqueWindowId,
        _ body: @Sendable @escaping (AXUIElement, UInt32, RunLoopJob) throws -> T?,
    ) -> T? {
        guard let thread, !isUnresponsiveDuringTermination, let nativeWindowId = self.nativeWindowId(of: windowId) else { return nil }
        let future = CompletableFuture<T?>()
        thread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { [windows] job in
            // The AX thread can already have removed a window still present in the main actor's tree.
            let result = try? windows.threadGuarded[nativeWindowId].flatMap { try body($0.ax, nativeWindowId, job) }
            future.complete(result)
        }
        // The AX thread might never run the job: a hung app (AX calls time out only after 1s each, see initAppBundle), or a die() on the
        // AX thread that waits for the main thread, which is here. Don't let one app block the quit
        guard let result = future.blockingGet(timeout: .seconds(2)) else {
            isUnresponsiveDuringTermination = true
            return nil
        }
        return result
    }

    func isWindowHeuristic(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<Bool> {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            window.isWindowHeuristic(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } ?? .succ(false)
    }

    func getAxUiElementWindowType(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<AxUiElementWindowType> {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            window.getWindowType(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } ?? .succ(.window)
    }

    func isDialogHeuristic(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<Bool> {
        try await withWindow(windowId, cm) { [appId] window, job in
            window.isDialogHeuristic(appId, windowLevel)
        } ?? .succ(false)
    }

    func setNativeFullscreen(_ windowId: OpaqueWindowId, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        let nativeWindowId = self.nativeWindowId(of: windowId)
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            if let nativeWindowId { AppliedFrames.ofCurrentThread.forget(nativeWindowId) }
            window.set(Ax.isFullscreenAttr, value)
        }
    }

    func setNativeMinimized(_ windowId: OpaqueWindowId, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        let nativeWindowId = self.nativeWindowId(of: windowId)
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            if let nativeWindowId { AppliedFrames.ofCurrentThread.forget(nativeWindowId) }
            window.set(Ax.minimizedAttr, value)
        }
    }

    func dumpWindowAxInfo(windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> [String: Json] {
        try await withWindow(windowId, cm) { window, job in
            dumpAxRecursive(window, .window)
        } ?? [:]
    }

    func dumpAppAxInfo(_ cm: CancellationMode) async throws -> [String: Json] {
        try await thread?.runInLoop(cm) { [axApp] job in
            dumpAxRecursive(axApp.threadGuarded, .app)
        } ?? [:]
    }

    func getAxTitle(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> String? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.titleAttr).valueOrNil
        }
    }

    func isMacosNativeFullscreen(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.isFullscreenAttr).valueOrNil
        }
    }

    func isMacosNativeMinimized(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.minimizedAttr).valueOrNil
        }
    }

    func getMacosWindowNativeState(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> MacosWindowNativeState? {
        try await withWindow(windowId, cm) { window, job in
            let (isFullscreen, isMinimized) = window.getMultiple(Ax.isFullscreenAttr, Ax.minimizedAttr)
            if isFullscreen.valueOrNil == true { return .nativeFullscreen }
            if isMinimized.valueOrNil == true { return .nativeMinimized }
            return .normal
        }
    }

    @MainActor func getWindowLevel(_ windowId: OpaqueWindowId, _ cm: CancellationMode, fresh: Bool = false) async throws -> MacOsWindowLevel? {
        guard let nativeWindowId = self.nativeWindowId(of: windowId) else { return nil }
        return try await AppBundle::getWindowLevel(forNativeId: nativeWindowId, cm, fresh: fresh)
    }

    /// - Parameter onAppRefreshed: called as soon as the alive windows of the app are known, without waiting for
    ///   slower apps
    @MainActor static func refreshAllAndGetAliveWindowIds(
        frontmostAppBundleId: String?,
        onAppRefreshed: @MainActor (MacApp, [OpaqueWindowId: WindowLifeStatus]) async throws -> () = { _, _ in },
    ) async throws -> [MacApp: ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>] {
        for app in MacApp.allAppsMap.values { // gc dead apps
            try checkCancellation(.cancellable)
            if app.isDead {
                await app.destroy()
            }
        }
        return try await withThrowingTaskGroup(
            of: (MainActorRef<MacApp>, ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>).self,
            returning: [MacApp: ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>].self,
        ) { group in
            @MainActor func refreshTheApp(_ app: MacApp) {
                group.addTask { @Sendable @MainActor in
                    return (MainActorRef.init(app), try await app.refreshAndGetAliveWindowIds(frontmostAppBundleId: frontmostAppBundleId))
                }
            }
            // Register new apps
            for nsApp in NSWorkspace.shared.runningApplications {
                try checkCancellation(.cancellable)
                if nsApp.activationPolicy == .regular, let app = try await MacApp.getOrRegister(nsApp) {
                    refreshTheApp(app)
                }
            }
            for app in MacApp.allAppsMap.values {
                try checkCancellation(.cancellable)
                // "About this Mac" window, TouchID, and a lot of other utility windows
                // We don't monitor them actively as we do for regular apps, but if a window of one of those utility
                // apps got focused it will end up in allAppsMap
                if app.nsApp.activationPolicy != .regular {
                    refreshTheApp(app)
                }
            }
            var result: [MacApp: ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>] = [:]
            for try await (macAppRef, windowIds) in group {
                result[macAppRef.value] = windowIds
                if case .succ(let windowIds) = windowIds { try await onAppRefreshed(macAppRef.value, windowIds) }
            }
            return result
        }
    }

    @MainActor func refreshAndGetAliveWindowIds(frontmostAppBundleId: String?) async throws -> ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]> {
        if isDead {
            await destroy()
            return .succ([:])
        }
        guard let thread else { return .succ([:]) }
        let refreshed = try await thread
            .runInLoop(.cancellable) { [nsApp, windows, axApp, bgTabsScheduledForPrune] (job) -> ResOrTimeout<([UInt32: WindowLifeStatus], [UInt32: AxNativeTabGroupFingerprint])> in
                let axWindows: [WindowIdAndAxUiElement]
                switch axApp.threadGuarded.getIndividual(Ax.windowsAttr) {
                    case .succ(let it): axWindows = it
                    case .fail: axWindows = []
                    case .timeout: return .timeout
                }
                var aliveOrInvisible: [UInt32: AxWindow] = windows.threadGuarded.filter { !bgTabsScheduledForPrune.contains($0.key) }
                // Second line of defence against lock screen. See the first line of defence: closedWindowsCache
                // Second and third lines of defence are technically needed only to avoid potential flickering
                if frontmostAppBundleId != lockScreenAppBundleId {
                    aliveOrInvisible = try aliveOrInvisible.filter {
                        try job.checkCancellation()
                        return switch $0.value.ax.containingNativeWindowId() {
                            case .succ, .timeout: true
                            case .fail: false
                        }
                    }
                }

                var aliveWindowIds: Set<UInt32> = []
                for (id, window) in axWindows {
                    try job.checkCancellation()
                    try aliveOrInvisible.getOrRegisterAxWindow(windowId: id, window, nsApp, job)
                    aliveWindowIds.insert(id)
                }

                windows.threadGuarded = aliveOrInvisible
                return .succ((
                    aliveOrInvisible.keys.associate(with: { it in !experimentalNativeTabs || aliveWindowIds.contains(it) ? .alive : .invisible }),
                    aliveOrInvisible.mapValues(\.fingerprint),
                ))
            }
        guard case .succ((var aliveOrInvisible, let fingerprints)) = refreshed else { return .timeout }
        bgTabsScheduledForPrune = []
        // Ghost windows: on recent macOS versions, the AX element of a closed window might keep answering its window id.
        // A window that doesn't exist in WindowServer is dead for sure (minimized windows, windows of hidden apps,
        // background tabs, and windows on other macOS Spaces do exist there). https://github.com/nikitabobko/AeroSpace/issues/1615
        let existingInWindowServer = aliveOrInvisible.keys.toSet().filterExistingInWindowServer()
        aliveOrInvisible = aliveOrInvisible.filter { existingInWindowServer.contains($0.key) }
        windowsCount = aliveOrInvisible.count

        nonidempotentNativeTabSwapHeuristic(&aliveOrInvisible, fingerprints)

        var aliveOrInvisibleMap: [OpaqueWindowId: WindowLifeStatus] = [:]
        for (id, lifeStatus) in aliveOrInvisible {
            aliveOrInvisibleMap[getOrRegisterOpaqueWindowId(id)] = lifeStatus
        }
        for windowId in setFrameJobs.keys {
            if !aliveOrInvisibleMap.keys.contains(windowId) {
                setFrameJobs.removeValue(forKey: windowId)?.cancel()
            }
        }
        windowIdMapping.removeAll { windowId, _ in
            aliveOrInvisibleMap[windowId] == nil && MacWindow.allWindowsMap[windowId] == nil && !isInClosedWindowsCache(windowId)
        }
        return .succ(aliveOrInvisibleMap)
    }

    private var bgTabsScheduledForPrune: Set<UInt32> = []
    private var lifeStatusesOfLastRefresh: [UInt32: WindowLifeStatus] = [:]
    private var fingerprintsOfLastRefresh: [UInt32: AxNativeTabGroupFingerprint] = [:]
    @MainActor private func nonidempotentNativeTabSwapHeuristic(
        _ aliveOrInvisible: inout [UInt32: WindowLifeStatus],
        _ fingerprints: [UInt32: AxNativeTabGroupFingerprint],
    ) {
        if !experimentalNativeTabs { return }
        let noLongerAlive = lifeStatusesOfLastRefresh.filter { (id, lifeStatus) in lifeStatus == .alive && aliveOrInvisible[id] != .alive }
        let becameAlive = aliveOrInvisible.filter { (id, lifeStatus) in lifeStatus == .alive && lifeStatusesOfLastRefresh[id] != .alive }
        if let backgroundTabId = noLongerAlive.singleOrNil()?.key,
           let frontmostTabId = becameAlive.singleOrNil()?.key,
           let backgroundTabFingerprint = fingerprintsOfLastRefresh[backgroundTabId],
           backgroundTabFingerprint == fingerprints[frontmostTabId]
        {
            let tabGroupWindowId = getOrRegisterOpaqueWindowId(backgroundTabId)
            windowIdMapping.put(tabGroupWindowId, frontmostTabId)
            nativeTabGroupIds.insert(tabGroupWindowId)
            aliveOrInvisible[backgroundTabId] = nil
            bgTabsScheduledForPrune.insert(backgroundTabId)
        }

        lifeStatusesOfLastRefresh = aliveOrInvisible
        fingerprintsOfLastRefresh = fingerprints
    }

    // resolvedPid != pid: an app whose pid had to be resolved died, and the pid might already belong to another process
    private var isDead: Bool { nsApp.isTerminated || nsApp.resolvedPid != pid || !isProcessAlive(pid) }

    private func destroy() async {
        _ = await Task.startUnstructured { @MainActor [pid] in _ = MacApp.allAppsMap.removeValue(forKey: pid) }.result
        for (_, job) in setFrameJobs {
            job.cancel()
        }
        setFrameJobs = [:]
        thread?.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { job in CFRunLoopStop(CFRunLoopGetCurrent()) }
        thread = nil // Disallow all future job submissions
        shownAgainWindowCenterer?.stop()
        shownAgainWindowCenterer = nil
    }

    private func withWindow<T>(
        _ windowId: OpaqueWindowId,
        _ cm: CancellationMode,
        _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> T?,
    ) async throws -> T? {
        guard let nativeWindowId = self.nativeWindowId(of: windowId) else { return nil }
        return try await thread?.runInLoop(cm) { [windows] job in
            guard let window = windows.threadGuarded[nativeWindowId] else { return nil }
            return try body(window.ax, job)
        }
    }

    private func withWindowAsync(_ windowId: OpaqueWindowId, _ cm: CancellationMode, _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> ()) -> RunLoopJob {
        guard let nativeWindowId = self.nativeWindowId(of: windowId) else { return .cancelled }
        return thread?.runInLoopAsync(job: RunLoopJob(cm)) { [windows] job in
            guard let window = windows.threadGuarded[nativeWindowId] else { return }
            try? body(window.ax, job)
        } ?? .cancelled
    }
}

// periphery:ignore - Equatable
private struct AxNativeTabGroupFingerprint: Equatable, Sendable {
    var axSubrole: String
    var hasCloseButton: Bool
    var hasFullscreenButton: Bool
    var hasMinimizeButton: Bool
}

private final class AxWindow {
    let windowId: UInt32
    let ax: AXUIElement
    let fingerprint: AxNativeTabGroupFingerprint
    // periphery:ignore
    private let axSubscriptions: [AxSubscription] // keep subscriptions in memory

    private init(windowId: UInt32, _ ax: AXUIElement, _ fingerprint: AxNativeTabGroupFingerprint, _ axSubscriptions: [AxSubscription]) {
        self.windowId = windowId
        self.ax = ax
        self.fingerprint = fingerprint
        assert(!axSubscriptions.isEmpty)
        self.axSubscriptions = axSubscriptions
    }

    static func new(windowId: UInt32, _ ax: AXUIElement, _ nsApp: NSRunningApplication, _ job: RunLoopJob) throws -> AxWindow? {
        let (subrole, closeButton, fullscreenButton, minimizeButton) = ax.getMultiple(
            Ax.subroleAttr,
            Ax.closeButtonAttr,
            Ax.fullscreenButtonAttr,
            Ax.minimizeButtonAttr,
        )
        guard case .succ(let subrole) = subrole.asResOrTimeout,
              case .succ(let closeButton) = closeButton.asResOrTimeout,
              case .succ(let fullscreenButton) = fullscreenButton.asResOrTimeout,
              case .succ(let minimizeButton) = minimizeButton.asResOrTimeout
        else { return nil }
        let fingerprint = AxNativeTabGroupFingerprint(
            axSubrole: subrole ?? "",
            hasCloseButton: closeButton != nil,
            hasFullscreenButton: fullscreenButton != nil,
            hasMinimizeButton: minimizeButton != nil,
        )
        let handlers: HandlerToNotifKeyMapping = unsafe [
            (refreshObs, [kAXUIElementDestroyedNotification, kAXWindowDeminiaturizedNotification, kAXWindowMiniaturizedNotification]),
            (movedObs, [kAXMovedNotification]),
            (resizedObs, [kAXResizedNotification]),
        ]
        let subscriptions = try unsafe AxSubscription.bulkSubscribe(nsApp, ax, job, handlers, refcon: windowIdToRefcon(windowId))
        if subscriptions.isEmpty { return nil }
        return AxWindow(windowId: windowId, ax, fingerprint, subscriptions)
    }
}

extension [UInt32: AxWindow] {
    @discardableResult fileprivate mutating func getOrRegisterAxWindow(
        windowId id: UInt32,
        _ axWindow: AXUIElement,
        _ nsApp: NSRunningApplication,
        _ job: RunLoopJob,
    ) throws -> AxWindow? {
        if let existing = self[id] { return existing }
        // Delay new window detection if mouse is down
        // It helps with apps that allow dragging their tabs out to create new windows
        // https://github.com/nikitabobko/AeroSpace/issues/1001
        if isLeftMouseButtonDown { return nil }

        if let window = try AxWindow.new(windowId: id, axWindow, nsApp, job) {
            self[id] = window
            return window
        } else {
            return nil
        }
    }
}

private func getAxRect(window: AXUIElement) -> Rect? {
    let (topLeftCorner, size) = window.getMultiple(Ax.topLeftCornerAttr, Ax.sizeAttr)
    guard let topLeftCorner = topLeftCorner.valueOrNil, let size = size.valueOrNil else { return nil }
    return Rect(topLeftX: topLeftCorner.x, topLeftY: topLeftCorner.y, width: size.width, height: size.height)
}

private func setFrame(_ window: AXUIElement, _ topLeft: Point?, _ size: CGSize?, current: Rect? = nil, _ job: RunLoopJob) throws {
    // Position and size can't be changed atomically. In between, the window is either at the new position with the
    // old size, or at the old position with the new size. If the window moves and shrinks at the same time (e.g. the
    // right window exits fullscreen), setting the size first uncovers the part of the screen that stays covered by
    // the window anyway, and the desktop flashes there. Move first in such cases
    if let topLeft, let size, let current, shouldMoveBeforeResize(current, Rect(topLeft: topLeft, size: size)) {
        window.set(Ax.topLeftCornerAttr, topLeft)
        try job.checkCancellation()
        window.set(Ax.sizeAttr, size)
        return
    }
    // Set size and then the position. The order is important https://github.com/nikitabobko/AeroSpace/issues/143
    //                                                        https://github.com/nikitabobko/AeroSpace/issues/335
    if let size { window.set(Ax.sizeAttr, size) }
    try job.checkCancellation()
    if let topLeft { window.set(Ax.topLeftCornerAttr, topLeft) } else { return }
    try job.checkCancellation()
    if let size { window.set(Ax.sizeAttr, size) }
}

/// Returns true if the intermediate frame of "move, then resize" keeps more of the area that is covered by the window
/// both before and after the change than the intermediate frame of "resize, then move"
func shouldMoveBeforeResize(_ current: Rect, _ target: Rect) -> Bool {
    let stillCovered = current.intersection(target)
    if stillCovered.area <= 0 { return false }
    let movedFirst = Rect(topLeftX: target.topLeftX, topLeftY: target.topLeftY, width: current.width, height: current.height)
    let resizedFirst = Rect(topLeftX: current.topLeftX, topLeftY: current.topLeftY, width: target.width, height: target.height)
    return movedFirst.intersection(stillCovered).area > resizedFirst.intersection(stillCovered).area
}

/// macOS keeps the title bar of a window reachable: a window that is asked to go below the bottom edge of the screen
/// (that's what hiding in the corner does) ends up higher than requested, at the requested x.
/// Without accounting for it, a hidden window never has the frame that AeroSpace applied: every session asks the app
/// for the frame and applies the position again, and unhiding has to set the size (2 extra AX round trips)
/// Only for AeroSpace's own hiding in the corner, and only as far as a title bar: otherwise, a window that the app or
/// the user moved up right after hiding would be taken for where AeroSpace put it
func isPositionConstrainedByMacOs(requested: Point, actual: Point) -> Bool {
    abs(requested.x - actual.x) <= 1 && actual.y < requested.y - 1 && actual.y >= requested.y - maxTitleBarClampPx
}

private let maxTitleBarClampPx: CGFloat = 64

// Some undocumented magic
// References: https://github.com/koekeishiya/yabai/commit/3fe4c77b001e1a4f613c26f01ea68c0f09327f3a
//             https://github.com/rxhanson/Rectangle/pull/285
private func disableAnimations<T>(app: AXUIElement, _ appliedFrames: AppliedFrames, _ job: RunLoopJob, _ body: () throws -> T) throws -> T {
    let wasEnabled = appliedFrames.isEnhancedUserInterfaceEnabled(app)
    if wasEnabled {
        app.set(Ax.enhancedUserInterfaceAttr, false)
    }
    defer {
        if wasEnabled {
            app.set(Ax.enhancedUserInterfaceAttr, true)
        }
    }
    try job.checkCancellation()
    return try body()
}

/// Frames that AeroSpace applied to the windows of an app.
/// Lives in the AX thread of the app. The AX observers of the app are called on the same thread.
private final class AppliedFrames {
    private struct Entry {
        let topLeft: Point?
        let size: CGSize?
        /// The last size AeroSpace applied to the window. Survives position-only requests (hiding in the corner)
        let knownSize: CGSize?
        let appliedAt: UInt64
        var verifiedAt: UInt64
        var mightBeChangedExternally: Bool = false
        /// Where the window ended up instead of `topLeft`. See isPositionConstrainedByMacOs
        var constrainedTopLeft: Point? = nil
        var isHidingInCorner: Bool = false

        func matches(_ rect: Rect) -> Bool {
            // Hiding in the corner doesn't change the size. A window that changed its size there must get it back
            let expectedSize = size ?? (isHidingInCorner ? knownSize : nil)
            return ((constrainedTopLeft ?? topLeft).map { abs($0.x - rect.topLeftX) <= 1 && abs($0.y - rect.topLeftY) <= 1 } ?? true) &&
                (expectedSize.map { abs($0.width - rect.width) <= 1 && abs($0.height - rect.height) <= 1 } ?? true)
        }

        /// Only position-only requests (hiding in the corner) are checked: the window is where macOS allows it to
        /// be, asking again doesn't change anything
        func isConstrainedByMacOs(_ rect: Rect) -> Bool {
            guard isHidingInCorner, let topLeft, size == nil, constrainedTopLeft == nil else { return false }
            if let knownSize, abs(knownSize.width - rect.width) > 1 || abs(knownSize.height - rect.height) > 1 { return false }
            return isPositionConstrainedByMacOs(requested: topLeft, actual: rect.topLeftCorner)
        }
    }

    struct SizeToWrite { let size: CGSize? }

    private var entries: [UInt32: Entry] = [:]
    private var enhancedUserInterface: (isEnabled: Bool, checkedAt: UInt64)? = nil

    // Re-check the actual frame from time to time, in case we missed kAXMovedNotification/kAXResizedNotification
    private static let trustPeriodNs: UInt64 = 2_000_000_000
    // AX notifications caused by AeroSpace's own frame changes arrive shortly after the change
    private static let echoPeriodNs: UInt64 = 1_000_000_000
    private static let enhancedUserInterfaceTrustPeriodNs: UInt64 = 1_000_000_000

    static var ofCurrentThread: AppliedFrames {
        let key = "AeroSpace.AppliedFrames"
        if let existing = Thread.current.threadDictionary[key] as? AppliedFrames { return existing }
        let new = AppliedFrames()
        Thread.current.threadDictionary[key] = new
        return new
    }

    func forget(_ windowId: UInt32) {
        entries.removeValue(forKey: windowId)
    }

    /// The frame of the window, if AeroSpace knows it without asking the app
    func knownRect(_ windowId: UInt32) -> Rect? {
        guard let entry = entries[windowId], !entry.mightBeChangedExternally,
              let topLeft = entry.constrainedTopLeft ?? entry.topLeft, let size = entry.size ?? entry.knownSize else { return nil }
        return Rect(topLeft: topLeft, size: size)
    }

    func knownSize(_ windowId: UInt32) -> CGSize? {
        entries[windowId].flatMap { $0.mightBeChangedExternally ? nil : $0.knownSize }
    }

    func remember(_ windowId: UInt32, _ topLeft: Point?, _ size: CGSize?, knownSize: CGSize?, isHidingInCorner: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        entries[windowId] = Entry(
            topLeft: topLeft, size: size, knownSize: knownSize, appliedAt: now, verifiedAt: now, isHidingInCorner: isHidingInCorner,
        )
    }

    /// Returns nil if the requested frame is already applied. Otherwise, returns what needs to be written
    func plan(
        _ windowId: UInt32, _ window: AXUIElement, _ topLeft: Point?, _ size: CGSize?, isHidingInCorner: Bool, _ job: RunLoopJob,
    ) throws -> SizeToWrite? {
        guard let entry = entries[windowId] else { return SizeToWrite(size: size) }
        let now = DispatchTime.now().uptimeNanoseconds
        // A clamped position is only fine for hiding in the corner. See isPositionConstrainedByMacOs
        if entry.topLeft == topLeft && entry.size == size && entry.isHidingInCorner == isHidingInCorner {
            if !entry.mightBeChangedExternally && now - entry.verifiedAt < Self.trustPeriodNs { return nil }
            if let actual = getAxRect(window: window) {
                // The 'moved' notification of a slow app can arrive after the echo period, see isEcho
                if entry.isConstrainedByMacOs(actual) { entries[windowId]?.constrainedTopLeft = actual.topLeftCorner }
                if entry.matches(actual) || entry.isConstrainedByMacOs(actual) {
                    entries[windowId]?.verifiedAt = now
                    entries[windowId]?.mightBeChangedExternally = false
                    return nil
                }
            }
            return SizeToWrite(size: size)
        }
        // E.g. unhiding a window from the corner. Only the position changes, setting the size is 2 extra round trips
        if topLeft != nil, let size, !entry.mightBeChangedExternally, entry.knownSize == size {
            return SizeToWrite(size: nil)
        }
        return SizeToWrite(size: size)
    }

    /// Returns true if the window has the frame that AeroSpace has just applied.
    /// It means that kAXMovedNotification/kAXResizedNotification is caused by AeroSpace itself
    func isEcho(_ windowId: UInt32, _ window: AXUIElement) -> Bool {
        guard let entry = entries[windowId] else { return false }
        if DispatchTime.now().uptimeNanoseconds - entry.appliedAt < Self.echoPeriodNs,
           let actual = getAxRect(window: window)
        {
            if entry.matches(actual) { return true }
            if entry.isConstrainedByMacOs(actual) {
                entries[windowId]?.constrainedTopLeft = actual.topLeftCorner
                return true
            }
        }
        entries[windowId]?.mightBeChangedExternally = true
        return false
    }

    func isEnhancedUserInterfaceEnabled(_ app: AXUIElement) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        if let eui = enhancedUserInterface, now - eui.checkedAt < Self.enhancedUserInterfaceTrustPeriodNs {
            return eui.isEnabled
        }
        let isEnabled = app.getIndividual(Ax.enhancedUserInterfaceAttr).valueOrNil == true
        enhancedUserInterface = (isEnabled, now)
        return isEnabled
    }
}

/// Must be called on the AX thread of the app that owns the window (AX observers are called on that thread)
func isEchoOfFrameAppliedByAeroSpace(_ windowId: UInt32, _ window: AXUIElement) -> Bool {
    AppliedFrames.ofCurrentThread.isEcho(windowId, window)
}

/// The window id is smuggled through the refcon pointer of AX notifications (no allocation, nothing to free)
func windowIdToRefcon(_ windowId: UInt32) -> UnsafeMutableRawPointer? {
    unsafe UnsafeMutableRawPointer(bitPattern: UInt(windowId))
}

func refconToWindowId(_ refcon: UnsafeMutableRawPointer?) -> UInt32? {
    unsafe refcon.map { UInt32(truncatingIfNeeded: UInt(bitPattern: $0)) }
}

/// Exponential moving average of a latency, safe to write from one thread and read from another
final class LatencyEma: Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var _value: Double? = nil
    var value: Double? { lock.withLock { unsafe _value } }
    func record(_ sample: Double) {
        lock.withLock {
            unsafe _value = unsafe _value.map { $0 * 0.7 + sample * 0.3 } ?? sample
        }
    }
}
