import AppKit
import Common

struct CenterFloatingCommand: Command {
    let args: CenterFloatingCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let window = target.windowOrNil else { return .fail(io.err(noWindowIsFocused)) }
        guard window.isFloating else { return .fail(io.err("The window is not floating")) }
        if window.isHiddenInCorner { return .fail(io.err("The window is on an invisible workspace")) }

        let area = target.workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps
        let frame: Rect
        if let it = args.frame(in: area) {
            frame = it
        } else {
            guard let size = try? await window.getAxSize(.nonCancellable) else {
                return .fail(io.err("Can't get the size of the window"))
            }
            if args.width == nil && args.height == nil {
                window.setAxFrame(area.topLeftCornerOfCentered(size), nil)
                return .succ
            }
            frame = area.centered(args.resolveSize(in: area, currentSize: size))
        }
        window.setAxFrame(frame.topLeftCorner, frame.size)
        // The app has the last word on the size (minimal size, terminals resize by whole cells)
        let size = (try? await window.getAxSize(.nonCancellable)) ?? frame.size
        if abs(size.width - frame.width) > 1 || abs(size.height - frame.height) > 1 {
            window.setAxFrame(area.topLeftCornerOfCentered(size), nil)
        }
        window.lastFloatingSize = size
        return .succ
    }
}

extension CenterFloatingCmdArgs {
    /// nil if it depends on the current size of the window
    func frame(in area: Rect) -> Rect? {
        aspectRatio == nil && (width == nil || height == nil) ? nil : area.centered(resolveSize(in: area, currentSize: .zero))
    }

    /// - Parameter currentSize: used for the dimension that the args say nothing about
    func resolveSize(in area: Rect, currentSize: CGSize) -> CGSize {
        var width = self.width?.resolve(area.width)
        var height = self.height?.resolve(area.height)
        if let aspectRatio {
            if let height { width = height * aspectRatio } else if let width { height = width / aspectRatio }
        }
        let size = CGSize(width: width ?? currentSize.width, height: height ?? currentSize.height)
        // Keep the shape if the window doesn't fit, e.g. on a vertical monitor
        let scale = aspectRatio == nil ? 1 : min(1, area.width / size.width, area.height / size.height)
        return CGSize(width: min(size.width * scale, area.width), height: min(size.height * scale, area.height))
    }
}

extension Rect {
    /// The size is rounded so that the margins are whole points, and exactly the same on the opposite sides
    fileprivate func centered(_ size: CGSize) -> Rect {
        let x = max((width - size.width) / 2, 0).rounded()
        let y = max((height - size.height) / 2, 0).rounded()
        return Rect(topLeftX: minX + x, topLeftY: minY + y, width: width - 2 * x, height: height - 2 * y)
    }

    fileprivate func topLeftCornerOfCentered(_ size: CGSize) -> Point {
        Point(x: minX + max((width - size.width) / 2, 0).rounded(.down), y: minY + max((height - size.height) / 2, 0).rounded(.down))
    }
}

/// closedWindowsCache has put the window back where it was in the tree, that's why on-window-detected doesn't run for
/// it. But the app might show it at another place or size than the last time, or the user has resized it since.
/// center-floating is only about the frame. Apply it every time the window is shown
@MainActor
func centerFloatingOnWindowDetected(restoredWindow window: Window) async {
    if !window.isFloating || !config.onWindowDetected.contains(where: { !$0.run.centerFloatingCommands.isEmpty }) { return }
    for callback in config.onWindowDetected where await callback.matches(window) {
        for command in callback.run.centerFloatingCommands {
            _ = await command.run(.defaultEnv.withWindowId(window.windowId), .emptyStdin)
        }
        rememberCenterFloating(callback, window)
        if !callback.checkFurtherCallbacks { return }
    }
}

@MainActor
func rememberCenterFloating(_ callback: WindowDetectedCallback, _ window: Window) {
    if let args = callback.run.centerFloatingCommands.last?.args { window.centeredOnWindowDetected = args }
}

extension Shell where T == any Command {
    /// Conditional commands (&&, ||) are left out: whether they run depends on the commands that aren't run
    fileprivate var centerFloatingCommands: [CenterFloatingCommand] {
        switch self {
            case .cmd(let it): (it as? CenterFloatingCommand).asList()
            case .seq(let it): it.flatMap(\.centerFloatingCommands)
            case .empty, .pipe, .and, .or: []
        }
    }
}
