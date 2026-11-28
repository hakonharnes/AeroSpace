import AppKit
import Common

/// Hiding whole apps instead of moving their windows to a corner.
///
/// Moving a window is an AX request that the owning app processes on its main thread, so a workspace switch is as
/// slow as the slowest app on either workspace. Unhiding an app (`NSRunningApplication.unhide`) is handled by the
/// system: ~2ms, all windows of the app appear in the same frame, even if the app's main thread is busy. Hiding
/// takes longer (the app processes it), but it happens after the new workspace is already shown.
///
/// Only apps whose every managed window is on an invisible workspace can be hidden. Apps with windows on several
/// workspaces keep using the corner. Hiding itself takes the app 20-50ms, moving a window takes a responsive app
/// 1-3ms, so by default only apps measured to be slow at processing frame changes are hidden.

/// Apps hidden by AeroSpace (as opposed to apps hidden by the user with cmd-h)
@MainActor private var appsHiddenByAeroSpace: [pid_t: HideByAeroSpace] = [:]

private struct HideByAeroSpace {
    let requestedAt: Date
    /// hide() takes the app a while (longer if its main thread is busy). Until then isHidden is still false, which
    /// doesn't mean that the user unhid it
    var isConfirmed = false
}

/// An app that didn't hide within this time won't: its windows go to the corner instead
private let unconfirmedHideTimeout: TimeInterval = 10

@MainActor func isAppHiddenByAeroSpace(_ pid: pid_t) -> Bool { appsHiddenByAeroSpace[pid] != nil }

/// When AeroSpace unhid an app that it hid. The notifications of a quick hide/unhide/hide sequence (switching
/// workspaces back and forth) can arrive after AeroSpace has already moved on
@MainActor private var unhiddenByAeroSpaceAt: [pid_t: Date] = [:]
private let notificationLag: TimeInterval = 2

/// The app terminated
@MainActor func forgetAppHiddenByAeroSpace(_ pid: pid_t) {
    appsHiddenByAeroSpace[pid] = nil
    unhiddenByAeroSpaceAt[pid] = nil
}

/// macOS unhid the app: AeroSpace did, or the user (cmd-tab, Dock click)
@MainActor func onAppUnhidden(_ pid: pid_t) {
    // The notification of AeroSpace's own previous unhide. It's not about the hide that AeroSpace requested since then
    if let hide = appsHiddenByAeroSpace[pid], let unhiddenAt = unhiddenByAeroSpaceAt[pid], unhiddenAt < hide.requestedAt,
       hide.requestedAt.distance(to: .now) < notificationLag
    {
        return
    }
    appsHiddenByAeroSpace[pid] = nil
}

/// macOS hid the app. Returns true if AeroSpace is behind it, as opposed to the user (cmd-h)
@MainActor func onAppHidden(_ app: NSRunningApplication, _ pid: pid_t) -> Bool {
    if appsHiddenByAeroSpace[pid] != nil {
        appsHiddenByAeroSpace[pid]?.isConfirmed = true
        return true
    }
    // AeroSpace unhid the app while its hide was still in progress, and the hide won. The app's workspace is visible
    if let unhiddenAt = unhiddenByAeroSpaceAt[pid], unhiddenAt.distance(to: .now) < notificationLag {
        app.unhide()
        return true
    }
    return false
}

/// Called before laying out visible workspaces. Returns the apps that were unhidden
@MainActor func unhideAppsOfVisibleWorkspaces() -> Set<MacApp> {
    forgetAppsUnhiddenWithoutNotification()
    if appsHiddenByAeroSpace.isEmpty && !config.automaticallyUnhideMacosHiddenApps { return [] }
    var unhidden: Set<MacApp> = []
    // NSRunningApplication.isHidden is a LaunchServices round trip (~0.3ms). The function is called several times per
    // refresh session, don't ask every app, only the ones that have something to show
    let appsOfVisibleWindows = MacWindow.allWindows.filter { $0.workspaceForHiding?.isVisible == true }.map(\.macApp).toSet()
    for app in appsOfVisibleWindows {
        // Apps hidden by a previous AeroSpace instance that crashed (and so couldn't unhide them) are hidden by
        // "nobody". With automatically-unhide-macos-hidden-apps the user wants hidden apps back anyway
        let hiddenByUs = appsHiddenByAeroSpace[app.pid] != nil
        // hide() takes the app a while. isHidden of an app that is being hidden is still false, unhide it anyway
        if hiddenByUs || config.automaticallyUnhideMacosHiddenApps && app.nsApp.isHidden {
            app.nsApp.unhide()
            if hiddenByUs { unhiddenByAeroSpaceAt[app.pid] = .now }
            appsHiddenByAeroSpace[app.pid] = nil
            unhidden.insert(app)
        }
    }
    return unhidden
}

@MainActor private var lastSweepOfAppsHiddenByAeroSpace: Date = .distantPast

/// macOS tells when an app is unhidden or terminated (see GlobalObserver), the sweep is the safety net for missed
/// notifications. It asks every hidden app (a LaunchServices round trip each), that's why it's throttled
@MainActor private func forgetAppsUnhiddenWithoutNotification() {
    if appsHiddenByAeroSpace.isEmpty && unhiddenByAeroSpaceAt.isEmpty || lastSweepOfAppsHiddenByAeroSpace.distance(to: .now) < 1 { return }
    lastSweepOfAppsHiddenByAeroSpace = .now
    unhiddenByAeroSpaceAt = unhiddenByAeroSpaceAt.filter { $0.value.distance(to: .now) < notificationLag }
    for (pid, hide) in appsHiddenByAeroSpace {
        guard let app = MacApp.allAppsMap[pid] else {
            appsHiddenByAeroSpace[pid] = nil // Terminated
            continue
        }
        if app.nsApp.isHidden {
            appsHiddenByAeroSpace[pid]?.isConfirmed = true
        } else if hide.isConfirmed || hide.requestedAt.distance(to: .now) > unconfirmedHideTimeout {
            appsHiddenByAeroSpace[pid] = nil // The user unhid it in the meantime, or the app never hid
        }
    }
}

/// The frontmost app can't be hidden right away: macOS would activate some other app in response, which races with
/// the focus request AeroSpace is about to make. Its windows are left in place for a moment (instead of being moved
/// to the corner, which the app would have to process) and the app is hidden by the next refresh session, once the
/// new workspace's app is frontmost. If that doesn't happen within this time, the windows go to the corner
@MainActor private var frontmostHideDeferredSince: (pid: pid_t, since: Date)? = nil
private let frontmostHideDeferral: TimeInterval = 0.3

/// Apps that take longer than this to process a frame change (3 AX calls) are hidden rather than moved.
/// Responsive apps process a frame change in 1-3ms; hiding takes any app 20-50ms, so moving wins for them
private let slowAppFrameChangeMs: Double = 12

/// Hides the apps whose every window is on an invisible workspace. Returns the windows that still need the corner
@MainActor func hideAppsOfInvisibleWorkspaces(_ invisibleWindows: [MacWindow]) -> [MacWindow] {
    if config.hideAppsOnInvisibleWorkspaces == .never { return invisibleWindows }
    let frontmostPid = NSWorkspace.shared.frontmostApplication?.resolvedPid
    var remaining: [MacWindow] = []
    let byApp = Dictionary(grouping: invisibleWindows, by: { $0.macApp })
    for (app, windows) in byApp {
        let isSlow = (app.frameChangeLatencyMs.value ?? 0) > slowAppFrameChangeMs
        // An app that is already hidden stays hidden even if it got faster: unhiding it to move its windows would
        // show them for a moment
        let shouldHide = config.hideAppsOnInvisibleWorkspaces == .always || isSlow || isAppHiddenByAeroSpace(app.pid)
        let allInvisible = shouldHide && app.pid != myPid &&
            MacWindow.allWindows.filter { $0.macApp == app }.allSatisfy { $0.workspaceForHiding?.isVisible == false }
        if !allInvisible {
            remaining += windows
        } else if app.pid == frontmostPid {
            // Another app is about to become frontmost (the focused window belongs to it): wait for that
            let anotherAppGetsFocus = globalFocus.windowOrNil.map { $0.app.pid != app.pid } ?? false
            if let d = frontmostHideDeferredSince, d.pid == app.pid, d.since.distance(to: .now) > frontmostHideDeferral {
                remaining += windows // Took too long, give up on hiding for now
            } else if anotherAppGetsFocus {
                if frontmostHideDeferredSince?.pid != app.pid { frontmostHideDeferredSince = (app.pid, .now) }
            } else {
                remaining += windows
            }
        } else if !isAppHiddenByAeroSpace(app.pid) {
            // An app that the user hid (cmd-h) is the user's: unhiding it with its workspace would be wrong.
            // One LaunchServices round trip, only when an app is about to be hidden. An app that AeroSpace has just
            // unhid is still hidden until the unhide is processed
            let unhiddenRecently = unhiddenByAeroSpaceAt[app.pid].map { $0.distance(to: .now) < notificationLag } ?? false
            if !unhiddenRecently && app.nsApp.isHidden { continue }
            // The return value isn't trusted: hide() of an app whose unhide is in progress returns false, but the app
            // gets hidden. An app that really never hides is caught by unconfirmedHideTimeout
            app.nsApp.hide()
            appsHiddenByAeroSpace[app.pid] = HideByAeroSpace(requestedAt: .now)
            unhiddenByAeroSpaceAt[app.pid] = nil
        }
    }
    if let d = frontmostHideDeferredSince, d.pid != frontmostPid { frontmostHideDeferredSince = nil }
    return remaining
}

/// AeroSpace quits or gets disabled: give the apps back
@MainActor func unhideAllAppsHiddenByAeroSpace() {
    for pid in appsHiddenByAeroSpace.keys {
        MacApp.allAppsMap[pid]?.nsApp.unhide()
    }
    appsHiddenByAeroSpace = [:]
    unhiddenByAeroSpaceAt = [:]
}

extension MacWindow {
    /// Parked tabs follow the workspace of their active tab
    @MainActor var workspaceForHiding: Workspace? { (tabGroup?.active ?? self).visualWorkspace }
}
