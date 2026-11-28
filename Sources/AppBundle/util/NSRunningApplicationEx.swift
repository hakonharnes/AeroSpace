import AppKit
import Darwin

extension NSRunningApplication {
    var idForDebug: String {
        "PID: \(resolvedPid) ID: \(bundleIdentifier ?? executableURL?.description ?? "")"
    }

    /// Use it instead of `processIdentifier`.
    ///
    /// An app that is started by a launcher that `exec`s into it (e.g. Discord since 0.0.424: /Applications/Discord.app
    /// is a stub that execs into ~/Library/Application Support/discord/app-x/Discord.app) keeps the stub's pid, but
    /// LaunchServices loses the pid attribute of its registration, and `processIdentifier` is -1 forever. Without the
    /// pid, AX can't talk to the app and AeroSpace doesn't manage its windows. Find the pid by the executable path
    var resolvedPid: pid_t {
        let pid = processIdentifier
        if pid > 0 { return pid }
        return unresolvedPidCache.get(self) ?? -1
    }
}

/// Whether the process exists. `NSRunningApplication.isTerminated` stays false for an app that LaunchServices still
/// considers alive (e.g. "exited-with-subordinates" while a launchd job of the app, like Discord's ShipIt updater, is
/// registered), although the process is long gone
func isProcessAlive(_ pid: pid_t) -> Bool {
    if pid <= 0 { return false }
    return kill(pid, 0) == 0 || errno != ESRCH
}

private let unresolvedPidCache = UnresolvedPidCache()

private final class UnresolvedPidCache: Sendable {
    private let lock = NSLock()
    // Weak keys: an entry goes away together with the NSRunningApplication. NSRunningApplication equality is the
    // LaunchServices registration, not the object identity
    nonisolated(unsafe) private let cache = NSMapTable<NSRunningApplication, Entry>.weakToStrongObjects()

    private final class Entry {
        let pid: pid_t?
        let executable: String?
        let resolvedAt: Date
        init(_ pid: pid_t?, _ executable: String?) {
            self.pid = pid
            self.executable = executable
            self.resolvedAt = .now
        }
    }

    func get(_ app: NSRunningApplication) -> pid_t? {
        lock.withLock {
            if let entry = unsafe cache.object(forKey: app) {
                // The path check: the pid of a dead app can be reused by another process
                if let pid = entry.pid, executablePath(of: pid) == entry.executable { return pid }
                // Don't scan all processes on every refresh for an app that can't be resolved
                if entry.pid == nil && Date.now.timeIntervalSince(entry.resolvedAt) < 5 { return nil }
            }
            let executable = app.executableURL?.resolvingSymlinksInPath().path
            let pid = executable.flatMap { findPid(of: app, executable: $0) }
            unsafe cache.setObject(Entry(pid, executable), forKey: app)
            return pid
        }
    }
}

/// ~5ms for ~1000 processes. That's why the result is cached
private func findPid(of app: NSRunningApplication, executable: String) -> pid_t? {
    let count = proc_listallpids(nil, 0)
    if count <= 0 { return nil }
    var pids = [pid_t](repeating: 0, count: Int(count) + 64)
    let filled = pids.withUnsafeMutableBytes { unsafe proc_listallpids($0.baseAddress, Int32($0.count)) }
    if filled <= 0 { return nil }
    let candidates = pids.prefix(Int(filled)).filter { $0 > 0 && executablePath(of: $0) == executable }
    if candidates.count <= 1 { return candidates.first }
    // Several instances of the same executable: `exec` keeps the start time of the launcher, which is the launch date
    guard let launchDate = app.launchDate else { return nil }
    return candidates.min { abs(startTime(of: $0) - launchDate.timeIntervalSince1970) < abs(startTime(of: $1) - launchDate.timeIntervalSince1970) }
}

private func executablePath(of pid: pid_t) -> String? {
    var path = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
    guard unsafe proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
    return String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private func startTime(of pid: pid_t) -> Double {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard unsafe proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return .infinity }
    return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
}
