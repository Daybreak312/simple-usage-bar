import CoreServices
import Foundation

/// Paths of files changed under a directory tree, collected from FSEvents
/// (file-level events) until the consumer drains them. The consumer then
/// re-checks only those files instead of walking the whole tree.
///
/// Contract: every write to an included file after `start()` returns puts
/// its path in a later `drain()` — or, when FSEvents can't name the files
/// (events dropped, a directory moved, the root replaced), `mustRescan` is
/// set and the consumer walks the whole tree once. A path may show up even
/// though nothing changed (coalesced or late events); re-checking is cheap.
///
/// Paths are canonical (symlinks resolved, `/private/var/…`) — the form
/// FSEvents and `FileManager`'s directory enumerator both report.
///
/// A running stream retains the watcher; `stop()` releases it.
final class FileChangeWatcher: @unchecked Sendable {  // state behind lock
    struct Changes: Equatable {
        var paths: Set<String> = []
        /// Changes can't be attributed to files — walk the whole tree.
        var mustRescan = false
        /// Why `mustRescan` was set (first reason; for the log).
        var rescanReason: String?
    }

    /// Pending paths beyond this collapse into one rescan (memory bound).
    static let maxPendingPaths = 50_000

    let root: URL
    private let latency: TimeInterval
    private let include: @Sendable (Substring) -> Bool
    private let queue = DispatchQueue(label: "usagebar.file-change-watcher", qos: .utility)
    private let lock = NSLock()
    private var pending = Changes()
    private var stream: FSEventStreamRef?
    private var canonicalRoot: String

    /// `include` gets a changed file's path relative to the root (`a/b.jsonl`)
    /// and decides whether it matters. `latency` = seconds FSEvents gathers
    /// events before delivering them.
    init(root: URL, latency: TimeInterval = 2, include: @escaping @Sendable (Substring) -> Bool) {
        self.root = root.standardizedFileURL
        self.latency = latency
        self.include = include
        canonicalRoot = Self.canonicalPath(self.root.path)
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stream != nil
    }

    /// Starts the event stream (no-op when running). False = FSEvents
    /// refused; the consumer has to walk the tree itself.
    @discardableResult
    func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stream != nil { return true }
        canonicalRoot = Self.canonicalPath(root.path)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(self).toOpaque(),
            retain: nil,
            release: { info in
                guard let info else { return }
                Unmanaged<FileChangeWatcher>.fromOpaque(info).release()
            },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FileChangeWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self)
            for i in 0..<count {
                guard let path = list[i] as? String else { continue }
                watcher.record(canonicalPath: path, flags: flags[i])
            }
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagWatchRoot)
        guard let s = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, [root.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
        else {
            // The stream never took ownership of the context's retain.
            Unmanaged<FileChangeWatcher>.passUnretained(self).release()
            return false
        }
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else {
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)  // releases the context → the watcher
            return false
        }
        stream = s
        return true
    }

    func stop() {
        lock.lock()
        let s = stream
        stream = nil
        lock.unlock()
        guard let s else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
    }

    /// Changes since the previous drain; resets the pending set.
    func drain() -> Changes {
        lock.lock()
        defer { lock.unlock() }
        let out = pending
        pending = Changes()
        return out
    }

    /// Puts changes back (the consumer failed to process them).
    func restore(_ changes: Changes) {
        lock.lock()
        defer { lock.unlock() }
        pending.paths.formUnion(changes.paths)
        if changes.mustRescan { markRescan(changes.rescanReason ?? "restored") }
        boundPending()
    }

    // MARK: - Events

    /// One FSEvents event. Internal for tests (fed synthetic events).
    func record(canonicalPath: String, flags: FSEventStreamEventFlags) {
        lock.lock()
        defer { lock.unlock() }
        if let reason = Self.rescanReason(flags) {
            markRescan(reason)
            return
        }
        guard let relative = relativePath(canonicalPath) else { return }  // outside the tree
        if flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 {
            // A directory moved in or out carries files that get no events
            // of their own. Created/removed directories need nothing: files
            // written into them have their own events, and removed files'
            // state is cleaned up by the next full walk.
            if flags & UInt32(kFSEventStreamEventFlagItemRenamed) != 0 {
                markRescan("디렉터리 이동 \(canonicalPath)")
            }
            return
        }
        guard !relative.isEmpty, include(relative) else { return }
        pending.paths.insert(canonicalPath)
        boundPending()
    }

    /// Flags after which FSEvents can't say which files changed.
    static func rescanReason(_ flags: FSEventStreamEventFlags) -> String? {
        let checks: [(Int, String)] = [
            (kFSEventStreamEventFlagMustScanSubDirs, "MustScanSubDirs"),
            (kFSEventStreamEventFlagUserDropped, "UserDropped"),
            (kFSEventStreamEventFlagKernelDropped, "KernelDropped"),
            (kFSEventStreamEventFlagEventIdsWrapped, "EventIdsWrapped"),
            (kFSEventStreamEventFlagRootChanged, "RootChanged"),
            (kFSEventStreamEventFlagUnmount, "Unmount"),
        ]
        let hit = checks.filter { flags & UInt32($0.0) != 0 }.map(\.1)
        return hit.isEmpty ? nil : hit.joined(separator: "|")
    }

    private func markRescan(_ reason: String) {
        if !pending.mustRescan { pending.rescanReason = reason }
        pending.mustRescan = true
    }

    private func boundPending() {
        guard pending.paths.count > Self.maxPendingPaths else { return }
        pending.paths = []
        markRescan("변경 경로 \(Self.maxPendingPaths)개 초과")
    }

    /// Path below the root ("" = the root itself); nil = outside the tree.
    private func relativePath(_ canonical: String) -> Substring? {
        if canonical == canonicalRoot { return "" }
        guard canonical.hasPrefix(canonicalRoot + "/") else { return nil }
        return canonical.dropFirst(canonicalRoot.count + 1)
    }

    /// `realpath`, or the path as given when it can't be resolved (missing).
    static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
