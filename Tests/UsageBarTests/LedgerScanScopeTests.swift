import CoreServices
import Foundation
import XCTest
@testable import usagebar

/// Scoped ingest (FSEvents change set) vs. the full walk: same ledger.
extension UsageLedgerTests {
    /// A second ledger over the same projects tree, in its own directory.
    func makeTwinLedger(at time: Date? = nil) -> UsageLedger {
        let dir = claudeDir.deletingLastPathComponent().appendingPathComponent("claude-twin", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let t = time ?? now
        return UsageLedger(directory: dir, projectsRoot: projects, timeZone: kst, now: { t },
                           prices: { ModelPriceSource.bundledTable })
    }

    func testScopedIngestOfChangedPathsMatchesFullWalk() throws {
        try startTracking()
        try makeTwinLedger(at: start).ingest()
        let full = makeLedger()
        let scoped = makeTwinLedger()

        let f1 = sessionFile(s1)
        let subDir = project.appendingPathComponent("\(s1)/subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let f2 = subDir.appendingPathComponent("agent-a1.jsonl")
        let l = (1...6).map { assistant(session: s1, ts: "2026-11-19T01:0\($0):00.000Z", mid: "m\($0)") }

        func step(_ changed: [URL], _ body: () throws -> Void) throws {
            try body()
            let a = try full.ingest()
            let b = try scoped.ingest(only: Set(changed.map(\.path)))
            XCTAssertEqual(a.counted, b.counted)
            XCTAssertEqual(a.duplicates, b.duplicates)
            XCTAssertEqual(rows(full), rows(scoped))
        }
        try step([f1, f2]) { write([l[0], l[1]], file: f1); write([l[2]], file: f2) }
        try step([f1]) { write([l[3]], file: f1) }                       // grown
        try step([f1]) {                                                 // replaced (new inode)
            let tmp = project.appendingPathComponent("tmp.swap")
            write([l[0], l[1], l[3], l[4]], file: tmp)
            XCTAssertEqual(rename(tmp.path, f1.path), 0)
        }
        try step([f1]) {                                                 // truncated in place
            let h = try FileHandle(forWritingTo: f1)
            try h.truncate(atOffset: UInt64((l[0] + "\n").utf8.count))
            try h.close()
        }
        try step([f2]) { write([l[5]], file: f2) }
        try step([f1, f2]) {}                                            // spurious events: nothing new
        XCTAssertEqual(total(rows(scoped)).messages, 6)
    }

    func testScopedIngestReadsOnlyTheGivenPaths() throws {
        try startTracking()
        let ledger = makeLedger()
        let f1 = sessionFile(s1), f2 = sessionFile(s2)
        write([assistant(session: s1, ts: "2026-11-19T01:00:00.000Z", mid: "m1")], file: f1)
        write([assistant(session: s2, ts: "2026-11-19T01:00:00.000Z", mid: "m2")], file: f2)
        let r = try ledger.ingest(only: [f1.path])
        XCTAssertEqual(r.filesRead, 1)
        XCTAssertEqual(r.counted, 1)
        // The safety-net walk finds what no event named.
        XCTAssertEqual(try ledger.ingest().counted, 1)
        XCTAssertEqual(total(rows(ledger)).messages, 2)
    }

    func testWalkAndStatAgreeOnFileIdentity() throws {
        // The walk takes inode·size·mtime from the directory listing, the
        // scoped scan from stat(2): an unchanged file must look unchanged to
        // both, or every event would re-read it from 0.
        try startTracking()
        let ledger = makeLedger()
        let f = sessionFile(s1)
        write([assistant(session: s1, ts: "2026-11-19T01:00:00.000Z", mid: "m1")], file: f)
        XCTAssertEqual(try ledger.ingest().filesRead, 1)
        XCTAssertEqual(try ledger.ingest(only: [f.path]).filesRead, 0)
        write([assistant(session: s1, ts: "2026-11-19T01:01:00.000Z", mid: "m2")], file: f)
        let r = try ledger.ingest(only: [f.path])
        XCTAssertEqual(r.counted, 1)
        XCTAssertEqual(r.duplicates, 0, "continued from the walk's offset")
        XCTAssertEqual(try ledger.ingest().filesRead, 0)
    }

    func testScopedIngestDropsOffsetOfVanishedFile() throws {
        try startTracking()
        let ledger = makeLedger()
        let f = sessionFile(s1)
        let l1 = assistant(session: s1, ts: "2026-11-19T01:00:00.000Z", mid: "m1")
        write([l1], file: f)
        XCTAssertEqual(try ledger.ingest(only: [f.path]).counted, 1)
        try FileManager.default.removeItem(at: f)
        XCTAssertEqual(try ledger.ingest(only: [f.path]).filesRead, 0)
        // Recreated: read from 0, the dedup key stops a double count.
        write([l1, assistant(session: s1, ts: "2026-11-19T01:01:00.000Z", mid: "m2")], file: f)
        let r = try ledger.ingest(only: [f.path])
        XCTAssertEqual(r.counted, 1)
        XCTAssertEqual(r.duplicates, 1)
        XCTAssertEqual(total(rows(ledger)).messages, 2)
    }

    func testMemoryAndToolResultDirectoriesAreNotWalked() throws {
        try startTracking()
        let ledger = makeLedger()
        let memory = project.appendingPathComponent("memory", isDirectory: true)
        let results = project.appendingPathComponent("\(s1)/tool-results", isDirectory: true)
        // A project whose encoded cwd happens to be "memory" is still a project.
        let topMemory = projects.appendingPathComponent("memory", isDirectory: true)
        for d in [memory, results, topMemory] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        write([assistant(session: s1, ts: "2026-11-19T01:00:00.000Z", mid: "x1")],
              file: memory.appendingPathComponent("notes.jsonl"))
        write([assistant(session: s1, ts: "2026-11-19T01:00:00.000Z", mid: "x2")],
              file: results.appendingPathComponent("out.jsonl"))
        write([assistant(session: s2, ts: "2026-11-19T01:00:00.000Z", mid: "m1")],
              file: topMemory.appendingPathComponent("\(s2).jsonl"))
        XCTAssertEqual(try ledger.ingest().counted, 1)

        func isLog(_ url: URL) -> Bool { !ledger.sessionLogPaths([url.path]).isEmpty }
        XCTAssertFalse(isLog(memory.appendingPathComponent("notes.jsonl")))
        XCTAssertFalse(isLog(results.appendingPathComponent("out.jsonl")))
        XCTAssertFalse(isLog(URL(fileURLWithPath: sessionFile(s1).path + ".tmp")))
        XCTAssertFalse(isLog(URL(fileURLWithPath: "/elsewhere/x.jsonl")))
        XCTAssertTrue(isLog(topMemory.appendingPathComponent("\(s2).jsonl")))
        XCTAssertTrue(isLog(sessionFile(s1)))
        XCTAssertTrue(isLog(project.appendingPathComponent("\(s1)/subagents/agent-a.jsonl")))
        // The scoped scan applies the same rule.
        XCTAssertEqual(try ledger.ingest(only: [memory.appendingPathComponent("notes.jsonl").path]).filesRead, 0)
    }
}

final class FileChangeWatcherTests: XCTestCase {
    let root = URL(fileURLWithPath: "/tmp/fcw-root", isDirectory: true)

    func makeWatcher() -> FileChangeWatcher {
        FileChangeWatcher(root: root) { UsageLedger.isSessionLog(relativePath: $0) }
    }

    func flags(_ fs: Int...) -> FSEventStreamEventFlags {
        FSEventStreamEventFlags(fs.reduce(0, |))
    }

    func testCollectsIncludedFilesUntilDrained() {
        let w = makeWatcher()
        let file = flags(kFSEventStreamEventFlagItemIsFile, kFSEventStreamEventFlagItemModified)
        w.record(canonicalPath: "/tmp/fcw-root/p/a.jsonl", flags: file)
        w.record(canonicalPath: "/tmp/fcw-root/p/a.jsonl", flags: file)
        w.record(canonicalPath: "/tmp/fcw-root/p/b.txt", flags: file)
        w.record(canonicalPath: "/tmp/other/c.jsonl", flags: file)
        w.record(canonicalPath: "/tmp/fcw-root/p",
                 flags: flags(kFSEventStreamEventFlagItemIsDir, kFSEventStreamEventFlagItemCreated))
        XCTAssertEqual(w.drain(), .init(paths: ["/tmp/fcw-root/p/a.jsonl"]))
        XCTAssertEqual(w.drain(), .init(), "drain resets")
    }

    func testDroppedEventsRequireRescan() {
        for f in [kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped,
                  kFSEventStreamEventFlagKernelDropped, kFSEventStreamEventFlagRootChanged,
                  kFSEventStreamEventFlagEventIdsWrapped] {
            let w = makeWatcher()
            w.record(canonicalPath: "/tmp/fcw-root/p", flags: flags(f))
            let c = w.drain()
            XCTAssertTrue(c.mustRescan, "flag \(f)")
            XCTAssertNotNil(c.rescanReason)
        }
    }

    func testMovedDirectoryRequiresRescan() {
        let w = makeWatcher()
        w.record(canonicalPath: "/tmp/fcw-root/p",
                 flags: flags(kFSEventStreamEventFlagItemIsDir, kFSEventStreamEventFlagItemRenamed))
        XCTAssertTrue(w.drain().mustRescan)
    }

    func testRestoreAndPendingBound() {
        let w = makeWatcher()
        w.restore(.init(paths: ["/tmp/fcw-root/a.jsonl"]))
        XCTAssertEqual(w.drain().paths, ["/tmp/fcw-root/a.jsonl"])
        let many = Set((0...FileChangeWatcher.maxPendingPaths).map { "/tmp/fcw-root/\($0).jsonl" })
        w.restore(.init(paths: many))
        let c = w.drain()
        XCTAssertTrue(c.mustRescan)
        XCTAssertTrue(c.paths.isEmpty)
    }

    func testRealFSEventsReportAppendedFile() throws {
        let dir = makeTempDir()  // /var/… — FSEvents reports /private/var/…
        let sub = dir.appendingPathComponent("p", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let file = sub.appendingPathComponent("s.jsonl")
        FileManager.default.createFile(atPath: file.path, contents: Data("{}\n".utf8))
        let w = FileChangeWatcher(root: dir, latency: 0.1) { $0.hasSuffix(".jsonl") }
        let reported = FileChangeWatcher.canonicalPath(file.path)
        XCTAssertTrue(w.start())
        defer { w.stop() }
        Thread.sleep(forTimeInterval: 0.5)
        _ = w.drain()  // the create above may or may not be reported
        let h = try FileHandle(forWritingTo: file)
        h.seekToEndOfFile()
        h.write(Data("{}\n".utf8))
        try h.close()
        var got = FileChangeWatcher.Changes()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, !got.paths.contains(reported) {
            Thread.sleep(forTimeInterval: 0.1)
            let c = w.drain()
            got.paths.formUnion(c.paths)
            got.mustRescan = got.mustRescan || c.mustRescan
        }
        XCTAssertTrue(got.paths.contains(reported), "got \(got)")
        XCTAssertFalse(got.mustRescan)
    }
}

final class LedgerScannerScopeTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let changed = FileChangeWatcher.Changes(paths: ["/r/a.jsonl"])

    func scope(_ c: FileChangeWatcher.Changes, watching: Bool = true, last: Date?, after: TimeInterval = 60,
               force: Bool = false) -> Set<String>? {
        LedgerScanner.scope(changes: c, watching: watching, lastFullScan: last,
                            now: (last ?? t0).addingTimeInterval(after), force: force)
    }

    func testChangedPathsOnlyBetweenWalks() {
        XCTAssertEqual(scope(changed, last: t0), ["/r/a.jsonl"])
        XCTAssertEqual(scope(.init(), last: t0), [], "nothing changed: nothing to do")
    }

    func testWalksWhenFSEventsCannotBeTrusted() {
        XCTAssertNil(scope(changed, last: nil), "first scan")
        XCTAssertNil(scope(changed, last: t0, force: true), "refresh button")
        XCTAssertNil(scope(changed, watching: false, last: t0), "no watcher")
        XCTAssertNil(scope(.init(mustRescan: true), last: t0), "dropped events")
        XCTAssertNil(scope(changed, last: t0, after: LedgerScanner.fullScanInterval), "periodic safety net")
    }
}
