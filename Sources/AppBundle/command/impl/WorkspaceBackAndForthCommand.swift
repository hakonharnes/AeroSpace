import AppKit
import Common

struct WorkspaceBackAndForthCommand: Command {
    let args: WorkspaceBackAndForthCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = true // A window shown again must not pull the user back. See ClosedWindowsCacheTest

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        return .from(bool: prevFocusedWorkspace?.focusWorkspace() == true)
    }
}
