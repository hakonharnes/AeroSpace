import AppKit
import Common

/// Persists the layout (the tree of every workspace, floating windows, which workspace is on which monitor, the
/// focused workspace) to disk, so that it survives AeroSpace restarts (updates, crashes).
///
/// AeroSpace window ids (OpaqueWindowId) don't survive restarts, that's why the snapshot refers to the windows by
/// their macOS window ids. macOS window ids are stable as long as the app is running, that's all we need: restarting
/// AeroSpace doesn't restart the apps. After a reboot, the ids change (and can be reused by other windows), that's
/// why the snapshot remembers the boot time and is ignored after a reboot. https://github.com/nikitabobko/AeroSpace/issues/152
///
/// The restore itself reuses the lock screen machinery: the snapshot is loaded into closedWindowsCache before the
/// startup refresh session, and every detected window that is in the snapshot puts the world back. See closedWindowsCache.
/// The windows of the snapshot get their OpaqueWindowIds upfront. MacApp assigns them to the windows once it detects
/// them, see takePersistedOpaqueWindowId

private let persistedLayoutUrl: URL = {
    let stateHome = ProcessInfo.processInfo.environment["XDG_STATE_HOME"].map { URL(filePath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/state")
    return stateHome.appending(path: "aerospace/layout.json")
}()

private let bootTime: Int = {
    var tv = timeval()
    var size = MemoryLayout<timeval>.size
    return unsafe sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 ? Int(tv.tv_sec) : 0
}()

@MainActor let persistedLayoutWriter = PersistedLayoutWriter(url: persistedLayoutUrl)

@MainActor final class PersistedLayoutWriter {
    private let url: URL
    private let queue = DispatchQueue(label: "AeroSpace.persistLayout")
    private var lastScheduled: Data?
    private var pending: Data?
    private var debounce: Task<Void, Never>?

    init(url: URL) { self.url = url }

    func schedule(_ data: Data) {
        guard data != lastScheduled else { return }
        lastScheduled = data
        pending = data
        debounce?.cancel()
        debounce = Task.startUnstructured { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { self.submitPending() }
        }
    }

    private func submitPending() {
        guard let data = pending else { return }
        pending = nil
        queue.async { [url] in
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    func flush() {
        debounce?.cancel()
        submitPending()
        queue.sync {} // Wait for all submitted writes before exiting.
    }
}

/// Call it at the end of every refresh session. Writes only if something changed, debounced
@MainActor func persistLayoutIfNeeded() {
    if !config.restoreLayoutOnRestart || isStartup || isUnitTest { return }
    if let data = encodePersistedLayout(bootTime: bootTime, nativeIdOf: macosWindowIdAndPid) {
        persistedLayoutWriter.schedule(data)
    }
}

/// The macOS window id and the pid of the window. nil if the window can't be persisted
typealias NativeIdResolver = @MainActor (OpaqueWindowId) -> (id: UInt32, pid: pid_t)?

@MainActor private func macosWindowIdAndPid(_ windowId: OpaqueWindowId) -> (id: UInt32, pid: pid_t)? {
    guard let window = MacWindow.get(byId: windowId) as? MacWindow, let nativeWindowId = window.nativeWindowId else { return nil }
    return (nativeWindowId, window.app.pid)
}

@MainActor func encodePersistedLayout(bootTime: Int, nativeIdOf: NativeIdResolver) -> Data? {
    let workspaces = Workspace.all.map { PersistedWorkspace($0, nativeIdOf) }
    let layout = PersistedLayout(
        bootTime: bootTime,
        focusedWorkspace: globalFocus.workspace.name,
        monitors: globalUnsortedMonitorInfos.map(PersistedMonitor.init),
        workspaces: workspaces,
        // Not needed to restore. Kept so that the fork versions that required it can still read the file
        windowIds: workspaces.flatMap(\.allWindowIds).sorted(),
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try? encoder.encode(layout)
}

/// Loads the snapshot of the previous AeroSpace instance into closedWindowsCache.
/// Returns the name of the previously focused workspace, or nil if there is nothing to restore
@MainActor func loadPersistedLayout() -> String? {
    if !config.restoreLayoutOnRestart || isUnitTest { return nil }
    guard let data = try? Data(contentsOf: persistedLayoutUrl),
          let (world, focusedWorkspace) = decodePersistedLayout(data, expectedBootTime: bootTime)
    else { return nil }
    seedClosedWindowsCache(world)
    return focusedWorkspace
}

/// Returns nil if the layout can't be decoded or was persisted before a reboot (window ids are not stable across reboots)
@MainActor func decodePersistedLayout(_ data: Data, expectedBootTime: Int) -> (world: FrozenWorld, focusedWorkspace: String?)? {
    guard let layout = try? JSONDecoder().decode(PersistedLayout.self, from: data), layout.bootTime == expectedBootTime else { return nil }
    return (layout.toFrozenWorld(), layout.focusedWorkspace)
}

/// macOS window id -> the id that the window had in the persisted layout
@MainActor private var persistedOpaqueWindowIds: [UInt32: (id: OpaqueWindowId, pid: pid_t?)] = [:]

/// Returns the id of the window in the persisted layout, if the window is there
@MainActor func takePersistedOpaqueWindowId(_ nativeWindowId: UInt32, pid: pid_t) -> OpaqueWindowId? {
    guard let entry = persistedOpaqueWindowIds[nativeWindowId] else { return nil }
    // A different pid means a different window that reuses the id
    guard entry.pid == nil || entry.pid == pid else { return nil }
    persistedOpaqueWindowIds[nativeWindowId] = nil
    return entry.id
}

/// The persisted layout is only restored at startup
@MainActor func forgetPersistedLayout() {
    persistedOpaqueWindowIds = [:]
}

// The format of the file. Don't change it in incompatible ways: the file is written by the previous AeroSpace version

private struct PersistedLayout: Codable {
    let bootTime: Int?
    let focusedWorkspace: String?
    let monitors: [PersistedMonitor]
    let workspaces: [PersistedWorkspace]
    var windowIds: [UInt32]? = nil

    @MainActor func toFrozenWorld() -> FrozenWorld {
        var windowIds: Set<OpaqueWindowId> = []
        var nativeToOpaque: [UInt32: OpaqueWindowId] = [:]
        func frozen(_ window: PersistedWindow) -> FrozenWindow {
            // Without experimental-native-tabs, the id of a window is its macOS window id. See MacApp.opaqueWindowId(of:)
            let id = experimentalNativeTabs ? OpaqueWindowId.nextUniqId() : OpaqueWindowId(UInt64(window.id))
            persistedOpaqueWindowIds[window.id] = (id, window.pid)
            windowIds.insert(id)
            nativeToOpaque[window.id] = id
            return FrozenWindow(id: id, weight: window.weight)
        }
        func frozen(_ container: PersistedContainer) -> FrozenContainer {
            FrozenContainer(
                children: container.children.map {
                    switch $0 {
                        case .window(let w): .window(frozen(w))
                        case .container(let c): .container(frozen(c))
                    }
                },
                childIndicesInMruOrder: container.childIndicesInMruOrder ?? [],
                layout: container.layout,
                orientation: container.orientation,
                weight: container.weight,
            )
        }
        persistedOpaqueWindowIds = [:]
        var frozenMonitors: [FrozenMonitor] = []
        for monitor in monitors {
            let workspaces = workspaces.filter { $0.monitor.topLeftCorner == monitor.topLeftCorner }.map {
                let rootTilingNode = frozen($0.rootTilingNode)
                let floatingWindows = $0.floatingWindows.map(frozen)
                let macosUnconventionalWindows = $0.macosUnconventionalWindows.map(frozen)
                return FrozenWorkspace(
                    name: $0.name,
                    rootTilingNode: rootTilingNode,
                    floatingWindows: floatingWindows,
                    macosUnconventionalWindows: macosUnconventionalWindows,
                    mostRecentWindowId: $0.mostRecentWindowId.flatMap { nativeToOpaque[$0] },
                )
            }
            frozenMonitors.append(FrozenMonitor(
                visibleWorkspace: monitor.visibleWorkspace,
                topLeftCorner: monitor.topLeftCorner.asMyPoint,
                workspaces: workspaces,
            ))
        }
        return FrozenWorld(monitors: frozenMonitors, windowIds: windowIds)
    }
}

private struct PersistedMonitor: Codable {
    let topLeftCorner: CGPoint
    let visibleWorkspace: String

    @MainActor init(_ monitor: MonitorInfo) {
        topLeftCorner = monitor.rect.topLeftCorner.asCGPoint
        visibleWorkspace = monitor.visibleWorkspace.name
    }
}

private struct PersistedWorkspace: Codable {
    let name: String
    let monitor: PersistedMonitor
    let rootTilingNode: PersistedContainer
    let floatingWindows: [PersistedWindow]
    let macosUnconventionalWindows: [PersistedWindow]
    /// macOS window id. Absent in the files of older versions
    let mostRecentWindowId: UInt32?

    @MainActor init(_ workspace: Workspace, _ nativeIdOf: NativeIdResolver) {
        let frozen = FrozenWorkspace(workspace)
        name = frozen.name
        monitor = PersistedMonitor(workspace.workspaceMonitorInfo)
        rootTilingNode = PersistedContainer(frozen.rootTilingNode, nativeIdOf)
        floatingWindows = frozen.floatingWindows.compactMap { PersistedWindow($0, nativeIdOf) }
        macosUnconventionalWindows = frozen.macosUnconventionalWindows.compactMap { PersistedWindow($0, nativeIdOf) }
        mostRecentWindowId = frozen.mostRecentWindowId.flatMap { nativeIdOf($0)?.id }
    }

    var allWindowIds: [UInt32] { rootTilingNode.allWindowIds + floatingWindows.map(\.id) + macosUnconventionalWindows.map(\.id) }
}

private enum PersistedTreeNode: Codable {
    case container(PersistedContainer)
    case window(PersistedWindow)
}

private struct PersistedContainer: Codable {
    let children: [PersistedTreeNode]
    /// Indices in `children`, the most recently used child first. Absent in the files of older versions
    let childIndicesInMruOrder: [Int]?
    let layout: Layout
    let orientation: Orientation
    let weight: CGFloat

    @MainActor init(_ container: FrozenContainer, _ nativeIdOf: NativeIdResolver) {
        var newIndices: [Int: Int] = [:] // Windows that can't be persisted are dropped, the indices shift
        var children: [PersistedTreeNode] = []
        for (index, child) in container.children.enumerated() {
            let persisted: PersistedTreeNode? = switch child {
                case .window(let w): PersistedWindow(w, nativeIdOf).map { .window($0) }
                case .container(let c): .container(PersistedContainer(c, nativeIdOf))
            }
            if let persisted {
                newIndices[index] = children.count
                children.append(persisted)
            }
        }
        self.children = children
        childIndicesInMruOrder = container.childIndicesInMruOrder.compactMap { newIndices[$0] }
        layout = container.layout
        orientation = container.orientation
        weight = container.weight
    }

    var allWindowIds: [UInt32] {
        children.flatMap {
            switch $0 {
                case .window(let w): [w.id]
                case .container(let c): c.allWindowIds
            }
        }
    }
}

private struct PersistedWindow: Codable {
    /// macOS window id
    let id: UInt32
    /// The app that owned the window. A different pid means a different window that reuses the id
    let pid: pid_t?
    let weight: CGFloat

    @MainActor init?(_ window: FrozenWindow, _ nativeIdOf: NativeIdResolver) {
        guard let native = nativeIdOf(window.id) else { return nil }
        id = native.id
        pid = native.pid
        weight = window.weight
    }
}

extension FrozenMonitor {
    init(visibleWorkspace: String, topLeftCorner: Point, workspaces: [FrozenWorkspace]) {
        self.visibleWorkspace = visibleWorkspace
        self.topLeftCorner = topLeftCorner
        self.workspaces = workspaces
    }
}

extension FrozenWorkspace {
    init(
        name: String,
        rootTilingNode: FrozenContainer,
        floatingWindows: [FrozenWindow],
        macosUnconventionalWindows: [FrozenWindow],
        mostRecentWindowId: OpaqueWindowId?,
    ) {
        self.name = name
        self.mostRecentWindowId = mostRecentWindowId
        self.rootTilingNode = rootTilingNode
        self.floatingWindows = floatingWindows
        self.macosUnconventionalWindows = macosUnconventionalWindows
    }
}

extension FrozenContainer {
    init(children: [FrozenTreeNode], childIndicesInMruOrder: [Int], layout: Layout, orientation: Orientation, weight: CGFloat) {
        self.children = children
        self.childIndicesInMruOrder = childIndicesInMruOrder
        self.layout = layout
        self.orientation = orientation
        self.weight = weight
    }
}

extension FrozenWindow {
    init(id: OpaqueWindowId, weight: CGFloat) {
        self.id = id
        self.weight = weight
    }
}
