@testable import AppBundle
import Common
import Testing

/// Some apps hide a window instead of closing it and show the same window (same window id) again later,
/// e.g. the Raycast AI Chat window. AeroSpace sees a death and then a "new" window that is in closedWindowsCache.
/// The cache must not pull the user back to the workspace where the window was hidden once they navigated away
@MainActor
@Suite(.serializedGlobally)
struct ClosedWindowsCacheTest {
    init() { setUpWorkspacesForTests() }

    /// The windows are floating on workspace a and die the way MacWindow.garbageCollect handles it.
    /// Only the first death caches the world
    private func hideFloatingWindowsOnA(_ ids: [OpaqueWindowId] = [1]) {
        let a = Workspace.get(byName: "a")
        assertTrue(a.focusWorkspace())
        let windows = ids.map { TestWindow.new(id: $0, parent: a.floatingWindowsContainer) }
        cacheClosedWindowIfNeeded()
        for window in windows {
            window.unbindFromParent()
        }
    }

    /// What MacWindow.getOrRegister does with a window that it doesn't know
    private func showAgain(_ id: OpaqueWindowId = 1) async throws -> (restored: Bool, window: Window) {
        let window = TestWindow.new(id: id, parent: globalFocus.workspace.floatingWindowsContainer)
        return (try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window), window)
    }

    @Test func testWindowShownAgainAfterWorkspaceSwitchOpensOnFocusedWorkspace() async throws {
        defer { resetClosedWindowsCache() }
        hideFloatingWindowsOnA()
        assertEquals(await parseCommand("workspace b").cmdOrDie.run(.defaultEnv, .emptyStdin).exitCode.rawValue, 0)

        let (restored, window) = try await showAgain()
        assertFalse(restored)
        assertEquals(window.nodeWorkspace?.name, "b")
        assertEquals(mainMonitorInfo.visibleWorkspace.name, "b")
    }

    @Test func testWindowShownAgainAfterWorkspaceBackAndForthOpensOnFocusedWorkspace() async throws {
        defer { resetClosedWindowsCache() }
        _ = Workspace.get(byName: "b")
        hideFloatingWindowsOnA()
        _prevFocusedWorkspaceName = "b"
        assertEquals(await parseCommand("workspace-back-and-forth").cmdOrDie.run(.defaultEnv, .emptyStdin).exitCode.rawValue, 0)

        let (restored, window) = try await showAgain()
        assertFalse(restored)
        assertEquals(window.nodeWorkspace?.name, "b")
        assertEquals(mainMonitorInfo.visibleWorkspace.name, "b")
    }

    /// E.g. the app recreated the accessibility element of the window. Nothing has changed, the window is put back
    @Test func testWindowDetectedAgainWithoutNavigationIsRestored() async throws {
        defer { resetClosedWindowsCache() }
        hideFloatingWindowsOnA()

        let (restored, window) = try await showAgain()
        assertTrue(restored)
        assertEquals(window.nodeWorkspace?.name, "a")
    }

    @Test func testNavigationCommandsResetClosedWindowsCache() {
        for args in [["workspace", "b"], ["workspace-back-and-forth"], ["focus", "left"], ["focus-monitor", "next"], ["focus-back-and-forth"]] {
            assertEquals(parseCommand(args).cmdOrDie.shouldResetClosedWindowsCache, true, additionalMsg: args.joined(separator: " "))
        }
    }
}
