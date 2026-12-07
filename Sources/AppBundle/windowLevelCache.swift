import Common
import CoreGraphics
import Foundation

@MainActor private var cache: [UInt32: MacOsWindowLevel] = [:]

/// The entries of closed windows are never removed one by one. Start over once there are many of them
private let maxCachedWindowLevels = 1024

@MainActor func getWindowLevel(forNativeId windowId: UInt32, _: CancellationMode, fresh: Bool = false) async throws -> MacOsWindowLevel? {
    if !fresh, let existing = cache[windowId] { return existing }
    // A new window isn't tiled until its level is known. Ask WindowServer about this window only (~0.2ms).
    // Listing the windows of all apps (CGWindowListCopyWindowInfo) takes ~4ms for 260 windows
    guard let level = queryWindowLevel(windowId) else { return nil }
    if cache.count >= maxCachedWindowLevels { cache.removeAll(keepingCapacity: true) }
    cache[windowId] = level
    return level
}

private func queryWindowLevel(_ windowId: UInt32) -> MacOsWindowLevel? {
    // The array must contain raw CGWindowIDs, not boxed numbers
    var ids = unsafe [UnsafeRawPointer(bitPattern: UInt(windowId))]
    guard let array = unsafe CFArrayCreate(nil, &ids, ids.count, nil),
          let infos = CGWindowListCreateDescriptionFromArray(array) as? [NSDictionary],
          let info = infos.first(where: { ($0[kCGWindowNumber] as? NSNumber)?.uint32Value == windowId }),
          let windowLayer = (info[kCGWindowLayer] as? NSNumber)?.intValue
    else { return nil }
    return .new(windowLevel: windowLayer)
}

enum MacOsWindowLevel: Sendable, Equatable {
    case normalWindow
    case alwaysOnTopWindow
    case unknown(windowLevel: Int)

    static func new(windowLevel: Int) -> MacOsWindowLevel {
        switch windowLevel {
            case 0: .normalWindow
            case 3: .alwaysOnTopWindow
            default: .unknown(windowLevel: windowLevel)
        }
    }

    static func fromJson(_ json: Json) -> MacOsWindowLevel? {
        switch json {
            case .string("normalWindow"): .normalWindow
            case .string("alwaysOnTopWindow"): .alwaysOnTopWindow
            case .int(let int): .new(windowLevel: Int(exactly: int).orDie())
            default: nil
        }
    }

    func toJson() -> Json {
        switch self {
            case .normalWindow: .string("normalWindow")
            case .alwaysOnTopWindow: .string("alwaysOnTopWindow")
            case .unknown(let layerNumber): .int(layerNumber)
        }
    }
}

extension Set<UInt32> {
    /// Returns self if WindowServer can't be asked
    func filterExistingInWindowServer() -> Set<UInt32> {
        if isEmpty { return self }
        // The array must contain raw CGWindowIDs, not boxed numbers
        var ids = unsafe map { unsafe UnsafeRawPointer(bitPattern: UInt($0)) }
        guard let array = unsafe CFArrayCreate(nil, &ids, ids.count, nil),
              let infos = CGWindowListCreateDescriptionFromArray(array) as? [NSDictionary],
              !infos.isEmpty // Something is wrong. Don't kill all the windows
        else { return self }
        let existing = infos.compactMap { ($0[kCGWindowNumber] as? NSNumber)?.uint32Value }.toSet()
        return filter { existing.contains($0) }
    }

    /// Whether each window that exists in WindowServer is on screen (ordered in). nil if WindowServer can't be asked
    func onScreenStatusInWindowServer() -> [UInt32: Bool]? {
        if isEmpty { return [:] }
        var ids = unsafe map { unsafe UnsafeRawPointer(bitPattern: UInt($0)) }
        guard let array = unsafe CFArrayCreate(nil, &ids, ids.count, nil),
              let infos = CGWindowListCreateDescriptionFromArray(array) as? [NSDictionary],
              !infos.isEmpty
        else { return nil }
        var result: [UInt32: Bool] = [:]
        for info in infos {
            guard let id = (info[kCGWindowNumber] as? NSNumber)?.uint32Value else { continue }
            result[id] = (info[kCGWindowIsOnscreen] as? NSNumber)?.boolValue ?? false
        }
        return result
    }
}
