import XCTest
@testable import usagebar

@MainActor
final class LimitHitTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_795_000_000)

    private func local(_ pct: Double) -> AccountState {
        AccountState(
            account: Account(provider: .claude, kind: .localClaudeCLI, label: "a@example.com (로컬)"),
            snapshot: snapshot(five: 10, seven: pct, at: now))
    }

    private func stored(_ email: String, _ pct: Double) -> AccountState {
        AccountState(
            account: Account(provider: .claude, kind: .storedToken, label: email),
            snapshot: snapshot(five: 0, seven: pct, at: now))
    }

    private func decide(_ states: [AccountState], hit: Date?, lastRoll: Date? = nil) -> RollingEngine.Decision {
        RollingEngine.decide(states: states, now: now, limitHitAt: hit, lastRollAt: lastRoll,
                             hasRefreshToken: { _ in true })
    }

    private func rolledTo(_ d: RollingEngine.Decision) -> String? {
        if case .roll(let target, _) = d { return target.account.email }
        return nil
    }

    private func isStay(_ d: RollingEngine.Decision) -> Bool {
        if case .stay = d { return true }
        return false
    }

    func testLimitHitRollsAsHundred() {
        let hit = now.addingTimeInterval(-60)
        // 후보(95% 미만)가 있으면 그리로.
        XCTAssertEqual(rolledTo(decide([local(80), stored("b@example.com", 20)], hit: hit)), "b@example.com")
        // 전 계정 95% 이상이어도 100% 미만 중 최저 계정으로.
        XCTAssertEqual(
            rolledTo(decide([local(97), stored("b@example.com", 99), stored("c@example.com", 96)], hit: hit)),
            "c@example.com")
        // 기록이 없으면 같은 상태에서 교체 없음.
        XCTAssertTrue(isStay(decide([local(80), stored("b@example.com", 20)], hit: nil)))
    }

    func testLimitHitIgnoredBelow75() {
        let hit = now.addingTimeInterval(-60)
        XCTAssertTrue(isStay(decide([local(74), stored("b@example.com", 20)], hit: hit)))
    }

    func testLimitHitBeforeLastRollIgnored() {
        let hit = now.addingTimeInterval(-120)
        let roll = now.addingTimeInterval(-60)
        XCTAssertTrue(isStay(decide([local(80), stored("b@example.com", 20)], hit: hit, lastRoll: roll)))
        // 교체 뒤에 새로 난 기록은 유효.
        XCTAssertEqual(
            rolledTo(decide([local(80), stored("b@example.com", 20)], hit: now.addingTimeInterval(-30), lastRoll: roll)),
            "b@example.com")
    }

    func testLimitHitExpires() {
        let old = now.addingTimeInterval(-(RollingEngine.limitHitWindow + 1))
        XCTAssertTrue(isStay(decide([local(80), stored("b@example.com", 20)], hit: old)))
    }

    func testLimitHitStoreReadsLatest() throws {
        let dir = makeTempDir()
        let store = LimitHitStore(directory: dir)
        XCTAssertNil(store.latest(), "파일 없음")
        let lines = """
        {"v":1,"ts":1795000000000,"error":"rate_limit"}
        not json
        {"v":1,"ts":1795000300000,"error":"rate_limit"}
        {"v":1,"ts":1795000100000,"error":"rate_limit"}

        """
        try lines.write(to: store.url, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.latest(), Date(timeIntervalSince1970: 1_795_000_300))
        XCTAssertNotNil(store.modifiedAt())
    }

    func testHookCommandAppendsReadableLine() throws {
        // `usagebar hook print`가 내는 JSON 그대로 파싱해 matcher와 명령을 꺼낸다.
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(LimitHitStore.managedSettingsJSON().utf8)) as? [String: Any])
        let groups = try XCTUnwrap((json["hooks"] as? [String: Any])?["StopFailure"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0]["matcher"] as? String, "rate_limit")
        let hook = try XCTUnwrap((groups[0]["hooks"] as? [[String: Any]])?.first)
        XCTAssertEqual(hook["type"] as? String, "command")
        let command = try XCTUnwrap(hook["command"] as? String)

        // HOME을 임시 폴더로 두고 실제로 두 번 실행한다(공백 든 경로·기존 파일 추가).
        let home = makeTempDir()
        for _ in 0..<2 {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", command]
            proc.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            proc.standardInput = Pipe()
            let before = Date()
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0)
            let store = LimitHitStore(directory: home
                .appendingPathComponent("Library/Application Support/UsageBar/claude", isDirectory: true))
            let latest = try XCTUnwrap(store.latest())
            XCTAssertLessThanOrEqual(abs(latest.timeIntervalSince(before)), 2)
            XCTAssertEqual(JSONLines.objects(at: store.url).last?["error"] as? String, "rate_limit")
        }
        let file = home.appendingPathComponent("Library/Application Support/UsageBar/claude/limit-hits.jsonl")
        XCTAssertEqual(JSONLines.lineCount(at: file), 2)
    }

    func testExpiredWindowIgnored() {
        // UB-3: 429로 스냅샷이 묵은 채 7d 창 초기화 시각이 지났으면 옛 100%로 교체하지 않는다.
        var stale = local(100)
        stale.rateLimited = true
        stale.staleNote = "429로 인해 지연됨 · 재시도 10분 뒤"
        stale.snapshot?.sevenDay?.resetsAt = now.addingTimeInterval(-60)
        XCTAssertTrue(isStay(decide([stale, stored("b@example.com", 96)], hit: nil)))
        XCTAssertEqual(RollingEngine.liveTrip(stale.snapshot, now: now), 10, "남은 5h 값만")
        // 초기화 전이면 기존대로 교체.
        stale.snapshot?.sevenDay?.resetsAt = now.addingTimeInterval(3600)
        XCTAssertEqual(rolledTo(decide([stale, stored("b@example.com", 96)], hit: nil)), "b@example.com")
    }
}
