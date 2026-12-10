import AppKit
import Common

/// Some apps hide a window and show the same window again later, where it was the last time (e.g. Raycast AI Chat).
/// If the focus is on another monitor by then, on-window-detected moves the window (center-floating), but the user sees
/// it on the old monitor first. Raycast makes its window visible ~35ms after it announced the window
/// (kAXWindowCreatedNotification), and it's busy most of that time: only the first AX requests are answered in time.
/// The AX thread of the app often waits for the answer to another request at that moment.
///
/// That's why the windows that on-window-detected centers are awaited on a separate thread, which knows everything it
/// needs in advance. It only anticipates what on-window-detected is going to do. on-window-detected has the last word
final class ShownAgainWindowCenterer: Sendable {
    private struct HiddenWindow {
        let args: CenterFloatingCmdArgs
        let rect: Rect
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var focusedArea: Rect? = nil
    nonisolated(unsafe) private var hiddenWindows: [UInt32: HiddenWindow] = [:]
    nonisolated(unsafe) private var thread: Thread? = nil // Written once before the object is shared

    private init() {}

    @MainActor static func start(_ nsApp: NSRunningApplication) -> ShownAgainWindowCenterer {
        let result = ShownAgainWindowCenterer()
        let pid = nsApp.resolvedPid
        let thread = Thread { // Keeps the result alive as long as it's the refcon of the subscription
            $axTaskLocalAppThreadToken.withValue(AxAppThreadToken(pid: pid, idForDebug: nsApp.idForDebug)) {
                let handlers: HandlerToNotifKeyMapping = unsafe [(centerShownAgainWindow, [kAXWindowCreatedNotification])]
                let subscriptions = try? unsafe AxSubscription.bulkSubscribe(
                    nsApp, AXUIElementCreateApplication(pid), RunLoopJob(.nonCancellable), handlers,
                    refcon: Unmanaged.passUnretained(result).toOpaque(),
                )
                withExtendedLifetime((result, subscriptions)) {
                    if subscriptions?.isEmpty == false { CFRunLoopRun() }
                }
            }
        }
        thread.name = "ShownAgainWindowCenterer \(nsApp.idForDebug)"
        thread.qualityOfService = .userInteractive
        unsafe result.thread = thread
        thread.start()
        return result
    }

    func stop() {
        unsafe thread?.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { _ in CFRunLoopStop(CFRunLoopGetCurrent()) }
    }

    /// Where a new window goes: the monitor of the focused workspace
    @MainActor static func updateFocusedArea() {
        let area = TrayMenuModel.shared.isEnabled ? globalFocus.workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps : nil
        lock.withLock { unsafe focusedArea = area }
    }

    @MainActor func onWindowDeath(_ windowId: UInt32, _ args: CenterFloatingCmdArgs?) {
        let window = args.flatMap { args in queryWindowRectInWindowServer(windowId).map { HiddenWindow(args: args, rect: $0) } }
        Self.lock.withLock { unsafe hiddenWindows[windowId] = window }
    }

    fileprivate func center(_ ax: AXUIElement) {
        guard let windowId = ax.containingNativeWindowId().valueOrNil else { return } // on-window-detected has the last word
        let (hidden, area) = Self.lock.withLock { unsafe (hiddenWindows[windowId], Self.focusedArea) }
        guard let hidden, let area, let frame = hidden.args.frame(in: area), !frame.almostEquals(hidden.rect) else { return }
        // The position goes first. If the app answers only one request in time, the window is at least on the right
        // monitor. Besides, macOS cuts a window that grows on a monitor that is too small for it
        ax.set(Ax.topLeftCornerAttr, frame.topLeftCorner)
        ax.set(Ax.sizeAttr, frame.size)
    }
}

private func centerShownAgainWindow(_: AXObserver, ax: AXUIElement, _: CFString, refcon: UnsafeMutableRawPointer?) {
    guard let refcon = unsafe refcon else { return }
    unsafe Unmanaged<ShownAgainWindowCenterer>.fromOpaque(refcon).takeUnretainedValue().center(ax)
}
