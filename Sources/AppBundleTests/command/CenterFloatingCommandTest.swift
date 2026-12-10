@testable import AppBundle
import AppKit
@testable import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct CenterFloatingCommandTest {
    init() { setUpWorkspacesForTests() }

    private var area: Rect { globalFocus.workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps }

    private func newFloatingWindow(_ rect: Rect = Rect(topLeftX: 10, topLeftY: 20, width: 300, height: 200)) -> TestWindow {
        let window = TestWindow.new(id: 1, parent: globalFocus.workspace.floatingWindowsContainer, rect: rect)
        assertTrue(window.focusWindow())
        return window
    }

    private func run(_ command: String) async -> Int32 {
        await parseCommand(command).cmdOrDie.run(.defaultEnv, .emptyStdin).exitCode.rawValue
    }

    private func assertCentered(_ rect: Rect?, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let rect else {
            Issue.record("No rect", sourceLocation: sourceLocation)
            return
        }
        #expect(abs((rect.minX - area.minX) - (area.maxX - rect.maxX)) <= 1, sourceLocation: sourceLocation)
        #expect(abs((rect.minY - area.minY) - (area.maxY - rect.maxY)) <= 1, sourceLocation: sourceLocation)
    }

    @Test func testParse() {
        testParseSingleCommandSucc("center-floating", CenterFloatingCmdArgs(rawArgs: []))
        testParseSingleCommandSucc(
            "center-floating --width 900 --height 80.5%",
            CenterFloatingCmdArgs(rawArgs: []).with(\.width, .points(900)).with(\.height, .percent(80.5)),
        )
        testParseSingleCommandSucc(
            "center-floating --height 80% --aspect-ratio 3:2 --window-id 7",
            CenterFloatingCmdArgs(rawArgs: []).with(\.height, .percent(80)).with(\.aspectRatio, 1.5).with(\.windowId, 7),
        )
        let ratioMsg = "--aspect-ratio requires either --width or --height, but not both"
        testParseCommandFail("center-floating --aspect-ratio 4:3", msg: ratioMsg, exitCode: 2)
        testParseCommandFail("center-floating --width 50% --height 50% --aspect-ratio 4:3", msg: ratioMsg, exitCode: 2)
        for size in ["0", "101%", "%", "foo", "inf", "1e3"] {
            testParseCommandFail(
                "center-floating --width \(size)",
                msg: "ERROR: Failed to parse '\(size)' CLI argument: Expected a number of points (e.g. 900) or a percentage of the monitor (e.g. 80%)",
                exitCode: 2,
            )
        }
        for ratio in ["4", "4:", "4:0", "4:3:2"] {
            testParseCommandFail(
                "center-floating --width 900 --aspect-ratio \(ratio)",
                msg: "ERROR: Failed to parse '\(ratio)' CLI argument: Expected <width>:<height> (e.g. 4:3)",
                exitCode: 2,
            )
        }
    }

    /// The same shape and the same relative height on a wide monitor and on a laptop display
    @Test func testResolveSize() {
        let wide = Rect(topLeftX: 3, topLeftY: 35, width: 2746, height: 1114)
        let laptop = Rect(topLeftX: 2755, topLeftY: 666, width: 1434, height: 862)
        let vertical = Rect(topLeftX: 0, topLeftY: 0, width: 900, height: 1600)
        func size(_ command: String, _ area: Rect) -> CGSize {
            let cmd = parseCommand(command).cmdOrDie.flatten().singleOrNil() as? CenterFloatingCommand
            let size = cmd.orDie().args.resolveSize(in: area, currentSize: CGSize(width: 300, height: 200))
            return CGSize(width: size.width.rounded(), height: size.height.rounded())
        }
        assertEquals(size("center-floating --height 80% --aspect-ratio 4:3", wide), CGSize(width: 1188, height: 891))
        assertEquals(size("center-floating --height 80% --aspect-ratio 4:3", laptop), CGSize(width: 919, height: 690))
        assertEquals(size("center-floating --height 80% --aspect-ratio 4:3", vertical), CGSize(width: 900, height: 675)) // Keeps the shape
        assertEquals(size("center-floating --width 600 --aspect-ratio 3:2", laptop), CGSize(width: 600, height: 400))
        assertEquals(size("center-floating --width 50%", laptop), CGSize(width: 717, height: 200)) // The height isn't changed
        assertEquals(size("center-floating --width 3000 --height 50%", laptop), CGSize(width: 1434, height: 431)) // Doesn't fit
    }

    @Test func testCenterWithoutResize() async throws {
        let window = newFloatingWindow()
        assertEquals(await run("center-floating"), 0)
        let rect = try await window.getAxRect(.nonCancellable)
        assertEquals(rect?.size, CGSize(width: 300, height: 200))
        assertCentered(rect)
    }

    @Test func testCenterAndResize() async throws {
        let window = newFloatingWindow()
        assertEquals(await run("center-floating --width 50% --height 50%"), 0)
        let rect = try await window.getAxRect(.nonCancellable).orDie()
        #expect(abs(rect.width - area.width / 2) <= 1)
        #expect(abs(rect.height - area.height / 2) <= 1)
        assertEquals(rect.minX - area.minX, area.maxX - rect.maxX)
        assertEquals(rect.minY - area.minY, area.maxY - rect.maxY)
        assertEquals(window.lastFloatingSize, rect.size)
    }

    @Test func testAppRefusesTheSize() async throws {
        let window = newFloatingWindow()
        window.minSizeForTest = CGSize(width: 400, height: 350)
        assertEquals(await run("center-floating --width 100 --height 100"), 0)
        let rect = try await window.getAxRect(.nonCancellable)
        assertEquals(rect?.size, CGSize(width: 400, height: 350))
        assertCentered(rect)
    }

    @Test func testFail() async {
        assertEquals(await run("center-floating"), 2) // No window
        let window = newFloatingWindow()
        window.isHiddenInCornerForTest = true
        assertEquals(await run("center-floating"), 2)
        assertTrue(TestWindow.new(id: 2, parent: globalFocus.workspace.rootTilingContainer).focusWindow())
        assertEquals(await run("center-floating"), 2) // Tiling
    }

    /// The window is hidden by its app and shown again. closedWindowsCache restores it, on-window-detected doesn't run
    @Test func testRestoredWindowIsCenteredAgain() async throws {
        func callback(_ run: String, checkFurtherCallbacks: Bool = false) -> WindowDetectedCallback {
            WindowDetectedCallback(matcher: .command(parseCommand("true").cmdOrDie), checkFurtherCallbacks: checkFurtherCallbacks, rawRun: parseCommand(run).cmdOrDie)
        }
        let window = newFloatingWindow()

        config.onWindowDetected = [callback("layout tiling; false && center-floating --width 100 --height 100")]
        await centerFloatingOnWindowDetected(restoredWindow: window)
        assertEquals(try await window.getAxSize(.nonCancellable), CGSize(width: 300, height: 200))

        config.onWindowDetected = [
            callback("layout tiling", checkFurtherCallbacks: true),
            callback("layout tiling; center-floating --width 500 --height 400"),
            callback("center-floating --width 100 --height 100"),
        ]
        await centerFloatingOnWindowDetected(restoredWindow: window)
        assertTrue(window.isFloating) // The other commands don't run
        let rect = try await window.getAxRect(.nonCancellable).orDie()
        #expect(abs(rect.width - 500) <= 1 && abs(rect.height - 400) <= 1)
        assertCentered(rect)
        assertEquals(window.centeredOnWindowDetected?.width, .points(500))
    }
}
