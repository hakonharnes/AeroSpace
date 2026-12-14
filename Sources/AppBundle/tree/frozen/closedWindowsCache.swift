import AppKit
import Common

/// First line of defence against lock screen
///
/// When you lock the screen, all accessibility API becomes unobservable (all attributes become empty, window id
/// becomes nil, etc.) which tricks AeroSpace into thinking that all windows were closed.
/// That's why every time a window dies AeroSpace caches the "entire world" (unless window is already presented in the cache)
/// so that once the screen is unlocked, AeroSpace could restore windows to where they were
@MainActor private var closedWindowsCache = FrozenWorld(monitors: [], windowIds: [])

struct FrozenMonitor: Sendable {
    let visibleWorkspace: String
    let topLeftCorner: Point
    let workspaces: [FrozenWorkspace]

    @MainActor init(_ monitor: Monitor) {
        self.topLeftCorner = monitor.info.rect.topLeftCorner
        self.workspaces = monitor.getWorkspacesContainerOrCreate().children.map { FrozenWorkspace($0 as! Workspace) }
        self.visibleWorkspace = monitor.getWorkspacesContainerOrCreate().getVisibleWorkspaceOrCreate(parent: monitor).name
    }
}

struct FrozenWorkspace: Sendable {
    let name: String
    let rootTilingNode: FrozenContainer
    let floatingWindows: [FrozenWindow]
    let macosUnconventionalWindows: [FrozenWindow]
    let mostRecentWindowId: OpaqueWindowId?

    @MainActor init(_ workspace: Workspace) {
        name = workspace.name
        mostRecentWindowId = workspace.mostRecentWindowRecursive?.windowId
        rootTilingNode = FrozenContainer(workspace.rootTilingContainer)
        floatingWindows = workspace.floatingWindows.map(FrozenWindow.init)
        macosUnconventionalWindows =
            workspace.macOsNativeHiddenAppsWindowsContainer.children.map { FrozenWindow($0 as! Window) } +
            workspace.macOsNativeFullscreenWindowsContainer.children.map { FrozenWindow($0 as! Window) }
    }
}

@MainActor func cacheClosedWindowIfNeeded() {
    let allWs = Workspace.all
    let allWindowIds = allWs.flatMap { collectAllWindowIdsRecursive($0) }.toSet()
    if allWindowIds.isSubset(of: closedWindowsCache.windowIds) {
        return // already cached
    }
    closedWindowsCache = FrozenWorld(
        monitors: Monitor.all.map(FrozenMonitor.init),
        windowIds: allWindowIds,
        focusedWorkspace: globalFocus.workspace.name,
    )
}

@MainActor func isInClosedWindowsCache(_ windowId: OpaqueWindowId) -> Bool {
    closedWindowsCache.windowIds.contains(windowId)
}

@MainActor func restoreClosedWindowsCacheIfNeeded(
    newlyDetectedWindow: Window,
    anyDeadWindowLooksAlive: AnyDeadWindowLooksAlive = anyDeadWindowLooksAlive,
) async throws -> Bool {
    let world = closedWindowsCache
    if !isInClosedWindowsCache(newlyDetectedWindow.windowId) {
        return false
    }
    if isClosedWindowsCacheOutdated(world, newlyDetectedWindow, anyDeadWindowLooksAlive) {
        resetClosedWindowsCache()
        return false
    }
    // The other windows of this world that come back while it's restored are restored without asking again
    closedWindowsCache.isBeingRestored = true
    let monitors = globalUnsortedMonitorInfos
    let topLeftCornerToMonitorInfo = monitors.grouped { $0.rect.topLeftCorner }

    for monitor in closedWindowsCache.monitors {
        for frozenWorkspace in monitor.workspaces {
            let workspace = Workspace.get(byName: frozenWorkspace.name)
            _ = topLeftCornerToMonitorInfo[monitor.topLeftCorner]?
                .singleOrNil()?
                .bindWorkspace(workspace)
            for frozenWindow in frozenWorkspace.floatingWindows {
                MacWindow.get(byId: frozenWindow.id)?.bindAsFloatingWindow(to: workspace)
            }
            for frozenWindow in frozenWorkspace.macosUnconventionalWindows { // Will get fixed by normalizations
                MacWindow.get(byId: frozenWindow.id)?.bindAsFloatingWindow(to: workspace)
            }
            let prevRoot = workspace.rootTilingContainer // Save prevRoot into a variable to avoid it being garbage collected earlier than needed
            let potentialOrphans = prevRoot.allLeafWindowsRecursive
            prevRoot.unbindFromParent()
            restoreTreeRecursive(frozenContainer: frozenWorkspace.rootTilingNode, parent: workspace)
            for window in (potentialOrphans - workspace.rootTilingContainer.allLeafWindowsRecursive) {
                _ = try await window.relayoutWindow(on: workspace, .cancellable, forceTile: true)
            }
            if let mostRecentWindow = frozenWorkspace.mostRecentWindowId.flatMap({ MacWindow.get(byId: $0) }),
               mostRecentWindow.nodeWorkspace == workspace
            {
                mostRecentWindow.markAsMostRecentChild()
            }
        }

        _ = topLeftCornerToMonitorInfo[monitor.topLeftCorner]?
            .singleOrNil()?
            .setVisibleWorkspace(Workspace.get(byName: monitor.visibleWorkspace))
    }
    // Every window of the world is back, really gone, or hidden by its app. Forget the world, so that the next death
    // caches a fresh one. Otherwise a window that is hidden and shown again on the same workspace would keep the old
    // world for good
    if world.focusedWorkspace != nil, closedWindowsCache.windowIds == world.windowIds,
       !anyDeadWindowLooksAlive(world, deadWindowIds(of: world, except: newlyDetectedWindow), newlyDetectedWindow)
    {
        resetClosedWindowsCache()
    }
    return true
}

/// An app can hide a window and show the same window (the same window id) again later, e.g. the Raycast AI Chat
/// window. To AeroSpace the window dies and comes back, like the windows behind the lock screen. Restoring the world
/// cached when the window was hidden would pull the user back to where they were back then.
///
/// The cache is outdated if the user moved on to another workspace since, and nothing points to the lock screen: no
/// other window of the cached world is dead while it still looks alive. Navigation commands reset the cache right
/// away. This covers the native focus changes (cmd-tab, link clicks) too, which can't reset the cache themselves: an
/// app gets activated when the screen unlocks, too (#1216)
@MainActor private func isClosedWindowsCacheOutdated(
    _ world: FrozenWorld,
    _ newlyDetectedWindow: Window,
    _ anyDeadWindowLooksAlive: AnyDeadWindowLooksAlive,
) -> Bool {
    guard let focusedWorkspace = world.focusedWorkspace, !world.isBeingRestored else { return false }
    let topLeftCornerToMonitorInfo = globalUnsortedMonitorInfos.grouped { $0.rect.topLeftCorner }
    let hasUserMovedOn = focusedWorkspace != globalFocus.workspace.name || world.monitors.contains { frozenMonitor in
        topLeftCornerToMonitorInfo[frozenMonitor.topLeftCorner]?.singleOrNil()
            .map { $0.visibleWorkspace.name != frozenMonitor.visibleWorkspace } ?? false
    }
    if !hasUserMovedOn { return false }
    return !anyDeadWindowLooksAlive(world, deadWindowIds(of: world, except: newlyDetectedWindow), newlyDetectedWindow)
}

@MainActor private func deadWindowIds(of world: FrozenWorld, except window: Window) -> Set<OpaqueWindowId> {
    world.windowIds.filter { $0 != window.windowId && Window.get(byId: $0) == nil }
}

/// Returns true if any of the dead windows still looks alive, or if it can't tell
typealias AnyDeadWindowLooksAlive = @MainActor (_ world: FrozenWorld, _ deadWindowIds: Set<OpaqueWindowId>, _ newlyDetectedWindow: Window) -> Bool

@MainActor func anyDeadWindowLooksAlive(_ world: FrozenWorld, _ deadWindowIds: Set<OpaqueWindowId>, _ newlyDetectedWindow: Window) -> Bool {
    let apps = MacApp.allAppsMap.values
    let dead = deadWindowIds.compactMap { id in
        apps.lazy.compactMap { app in app.nativeWindowId(of: id).map { (id: id, nativeId: $0, app: app) } }.first
    }
    if dead.isEmpty { return false } // The apps of the dead windows quit
    // The newly detected window exists for sure. It keeps WindowServer from answering nothing, which means "unknown"
    guard let anchor = (newlyDetectedWindow as? MacWindow)?.nativeWindowId, !dead.contains(where: { $0.nativeId == anchor }),
          let isOnScreen = dead.map(\.nativeId).toSet().union([anchor]).onScreenStatusInWindowServer()
    else { return true }
    let macosUnconventional = world.macosUnconventionalWindowIds
    return dead.contains {
        deadWindowLooksAlive(
            isOnScreen: isOnScreen[$0.nativeId],
            isAppHidden: $0.app.nsApp.isHidden,
            wasMacosUnconventional: macosUnconventional.contains($0.id),
        )
    }
}

/// The lock screen hides windows from the accessibility API, but they stay where they were: on screen (a window of an
/// invisible workspace sits in a screen corner) or in their hidden app (AeroSpace hides slow apps instead). A window
/// that its app hid itself (Raycast AI Chat) is off screen while its app isn't hidden. It doesn't point to the lock
/// screen. Native fullscreen windows are off screen on their own Space, count them to be safe
/// - Parameter isOnScreen: nil if the window is gone from WindowServer
func deadWindowLooksAlive(isOnScreen: Bool?, isAppHidden: Bool, wasMacosUnconventional: Bool) -> Bool {
    guard let isOnScreen else { return false }
    return isOnScreen || isAppHidden || wasMacosUnconventional
}

extension FrozenWorld {
    var macosUnconventionalWindowIds: Set<OpaqueWindowId> {
        monitors.flatMap(\.workspaces).flatMap(\.macosUnconventionalWindows).map(\.id).toSet()
    }
}

@MainActor
@discardableResult
private func restoreTreeRecursive(frozenContainer: FrozenContainer, parent: NonLeafTreeNodeObject) -> TilingContainer {
    let container = TilingContainer(
        parent: parent,
        adaptiveWeight: frozenContainer.weight,
        frozenContainer.orientation,
        frozenContainer.layout,
        index: INDEX_BIND_LAST,
    )
    // The indices refer to frozenContainer.children. Windows that are gone are skipped, so they can't refer to
    // container.children
    var restored: [Int: TreeNode] = [:]
    defer {
        for index in frozenContainer.childIndicesInMruOrder.reversed() {
            restored[index]?.markAsMostRecentChild()
        }
    }

    for (index, child) in frozenContainer.children.enumerated() {
        switch child {
            case .window(let w):
                guard let window = MacWindow.get(byId: w.id) else { continue }
                window.bind(to: container, adaptiveWeight: w.weight, index: INDEX_BIND_LAST)
                restored[index] = window
            case .container(let c):
                restored[index] = restoreTreeRecursive(frozenContainer: c, parent: container)
        }
    }
    return container
}

// Consider the following case:
// 1. Close window
// 2. The previous step lead to caching the whole world
// 3. Change something in the layout
// 4. Lock the screen
// 5. The cache won't be updated because all alive windows are already cached
// 6. Unlock the screen
// 7. The wrong cache is used
//
// That's why we have to reset the cache every time layout changes. The layout can only be changed by running commands
// and with mouse manipulations
@MainActor func resetClosedWindowsCache() {
    closedWindowsCache = FrozenWorld(monitors: [], windowIds: [])
}

/// Used by the persisted layout to restore the world of the previous AeroSpace instance at startup
@MainActor func seedClosedWindowsCache(_ world: FrozenWorld) {
    closedWindowsCache = world
}
