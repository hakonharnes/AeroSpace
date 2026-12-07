import Common

struct FrozenWorld {
    let monitors: [FrozenMonitor]
    let windowIds: Set<OpaqueWindowId>
    /// The focused workspace when a window died, see isClosedWindowsCacheOutdated.
    /// nil: the world of the previous AeroSpace instance, which is always restored
    var focusedWorkspace: String? = nil
    var isBeingRestored = false
}

func collectAllWindowIdsRecursive(_ node: TreeNode) -> [OpaqueWindowId] {
    if let window = node as? Window { return [window.windowId] }
    var result = [OpaqueWindowId]()
    for child in node.children {
        result += collectAllWindowIdsRecursive(child)
    }
    return result
}
