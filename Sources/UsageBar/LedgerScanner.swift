import Foundation

/// App-side schedule of the usage ledger: one background scan of the session
/// logs (plus the daily price-table refresh) about once a minute, driven by
/// the poller's 15 s tick. Views showing ledger data observe `updatedAt`.
///
/// A scan re-checks only the session files FSEvents reported as changed
/// (`FileChangeWatcher`); the whole projects tree (thousands of directories)
/// is walked only as a safety net — at the first scan, every
/// `fullScanInterval`, when FSEvents lost track (dropped events, moved
/// directories), after a failed scan, on the refresh button, and on every
/// scan while the watcher isn't running yet (or can't run).
///
/// Not covered by events: a `*.jsonl` symlink whose target lies outside the
/// projects tree (FSEvents reports the target's path) — picked up by the
/// periodic walk. Claude Code writes none.
@MainActor
final class LedgerScanner: ObservableObject {
    static let shared = LedgerScanner()

    /// Minimum gap between scan starts. With the 15 s tick this lands on a
    /// scan every 60 s (PRD: 1분 이내); FSEvents latency adds ~2 s.
    static let interval: TimeInterval = 45
    /// Safety-net walk of the whole tree, whatever FSEvents says.
    nonisolated static let fullScanInterval: TimeInterval = 20 * 60

    /// When a scan last finished that added something (or the price table
    /// changed) — set once after the first scan too, so views load.
    @Published private(set) var updatedAt: Date?

    private let ledger: UsageLedger
    private let prices: ModelPriceSource
    private let watcher: FileChangeWatcher
    private var lastStart: Date?
    private var lastFullScan: Date?
    private var running = false
    private var watchFailureLogged = false

    init(ledger: UsageLedger = .shared, prices: ModelPriceSource = .shared) {
        self.ledger = ledger
        self.prices = prices
        watcher = FileChangeWatcher(root: ledger.projectsRoot) { UsageLedger.isSessionLog(relativePath: $0) }
    }

    /// Kick off one scan when due. The scan does blocking file and SQLite
    /// I/O, so it runs on a GCD utility queue — never on the main thread or
    /// the Swift concurrency pool; the caller never waits on it. `force` (a
    /// window's refresh button) skips the interval and walks the whole tree,
    /// never overlaps a running scan.
    func scanIfDue(now: Date = Date(), force: Bool = false) {
        guard !running,
              force || lastStart.map({ now.timeIntervalSince($0) >= Self.interval }) ?? true else { return }
        lastStart = now
        // Watch before walking: a change during the walk is caught either by
        // the walk or by the next drain. A watcher started just now saw
        // nothing before this moment, so this scan still walks.
        let watching = watcher.isRunning
        if !watching { _ = startWatcher() }
        let changes = watcher.drain()
        if let reason = changes.rescanReason { JSONLines.log("사용량 장부 전체 검사: \(reason)") }
        let scope = Self.scope(changes: changes, watching: watching, lastFullScan: lastFullScan,
                               now: now, force: force)
        running = true
        let ledger = self.ledger
        let prices = self.prices
        Task { [weak self] in
            let result: Result<Bool, Error> = await withCheckedContinuation { done in
                DispatchQueue.global(qos: .utility).async {
                    // Nothing changed since the last scan: no SQLite either.
                    if let scope, scope.isEmpty { return done.resume(returning: .success(false)) }
                    done.resume(returning: Result { try ledger.ingest(only: scope).counted > 0 })
                }
            }
            let repriced = await prices.refreshIfStale()
            self?.finished(result, full: scope == nil, startedAt: now, changes: changes, repriced: repriced)
        }
    }

    /// What one scan covers: nil = walk the whole tree, a set = just these
    /// paths (empty = nothing to do).
    nonisolated static func scope(changes: FileChangeWatcher.Changes, watching: Bool, lastFullScan: Date?,
                                  now: Date, force: Bool) -> Set<String>? {
        guard let lastFullScan, !force, watching, !changes.mustRescan,
              now.timeIntervalSince(lastFullScan) < fullScanInterval else { return nil }
        return changes.paths
    }

    private func startWatcher() -> Bool {
        let ok = watcher.start()
        if !ok, !watchFailureLogged {
            watchFailureLogged = true
            JSONLines.log("세션 기록 변경 감시(FSEvents) 시작 실패 — 매 주기 전체 검사")
        }
        return ok
    }

    private func finished(_ result: Result<Bool, Error>, full: Bool, startedAt: Date,
                          changes: FileChangeWatcher.Changes, repriced: Bool) {
        running = false
        var added = false
        switch result {
        case .success(let a):
            added = a
            if full { lastFullScan = startedAt }
        case .failure(let error):
            JSONLines.log("사용량 장부 집계 실패: \(error.localizedDescription)")
            // What this scan was to cover isn't recorded — hand it back.
            var retry = changes
            if full {
                retry.mustRescan = true
                retry.rescanReason = retry.rescanReason ?? "직전 전체 검사 실패"
            }
            watcher.restore(retry)
        }
        if added || repriced || updatedAt == nil { updatedAt = Date() }
    }
}
