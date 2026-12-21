import XCTest
@testable import usagebar

@MainActor
final class RollingDecisionTests: XCTestCase {
    private func local(_ pct: Double, rateLimited: Bool = false) -> AccountState {
        var s = AccountState(
            account: Account(provider: .claude, kind: .localClaudeCLI, label: "a@example.com (로컬)"),
            snapshot: snapshot(five: 10, seven: pct))
        if rateLimited {
            s.rateLimited = true
            s.staleNote = "429로 인해 지연됨 · 재시도 10분 뒤"
        }
        return s
    }

    private func stored(_ email: String, _ pct: Double) -> AccountState {
        AccountState(
            account: Account(provider: .claude, kind: .storedToken, label: email),
            snapshot: snapshot(five: 0, seven: pct))
    }

    private func decide(_ states: [AccountState]) -> RollingEngine.Decision {
        RollingEngine.decide(states: states, hasRefreshToken: { _ in true })
    }

    private func rolledTo(_ d: RollingEngine.Decision) -> String? {
        if case .roll(let target, _) = d { return target.account.email }
        return nil
    }

    private func isExhausted(_ d: RollingEngine.Decision) -> Bool {
        if case .exhausted = d { return true }
        return false
    }

    private func isStay(_ d: RollingEngine.Decision) -> Bool {
        if case .stay = d { return true }
        return false
    }

    func testRateLimitRetryIsTenMinutes() {
        // Retry-After 값과 무관하게 고정 10분.
        XCTAssertEqual(Poller.nextDelay(after: UsageBarError.rateLimited(retryAfter: 60), normal: 180), 600)
        XCTAssertEqual(Poller.nextDelay(after: UsageBarError.rateLimited(retryAfter: 3600), normal: 180), 600)
        XCTAssertEqual(Poller.nextDelay(after: UsageBarError.rateLimited(retryAfter: nil), normal: 180), 600)
        XCTAssertEqual(Poller.nextDelay(after: URLError(.timedOut), normal: 180), 180)
    }

    func testRateLimitedActiveAbove75Rolls() {
        let d = decide([local(96, rateLimited: true), stored("b@example.com", 20)])
        XCTAssertEqual(rolledTo(d), "b@example.com")
        let d75 = decide([local(75, rateLimited: true), stored("b@example.com", 20)])
        XCTAssertEqual(rolledTo(d75), "b@example.com")
    }

    func testRateLimitedActiveBelow75Waits() {
        XCTAssertTrue(isStay(decide([local(74, rateLimited: true), stored("b@example.com", 20)])))
    }

    func testNormalRollAt95() {
        XCTAssertTrue(isStay(decide([local(94), stored("b@example.com", 20)])))
        XCTAssertEqual(rolledTo(decide([local(95), stored("b@example.com", 20)])), "b@example.com")
    }

    func testAllAbove95WaitsBelow100() {
        let d = decide([local(97), stored("b@example.com", 96), stored("c@example.com", 98)])
        XCTAssertTrue(isExhausted(d))
    }

    func testAllAbove95RollsAt100ToLowest() {
        var first = stored("b@example.com", 98)
        first.account.rollPriority = 0  // 우선순위보다 여유(낮은 지표)가 먼저
        let d = decide([local(100), first, stored("c@example.com", 96), stored("d@example.com", 100)])
        XCTAssertEqual(rolledTo(d), "c@example.com")
        // 활성 계정 조회가 429여도 마지막 값이 100%면 같은 규칙.
        XCTAssertEqual(
            rolledTo(decide([local(100, rateLimited: true), stored("b@example.com", 96)])),
            "b@example.com")
        // 전부 100%면 옮길 곳 없음.
        XCTAssertTrue(isExhausted(decide([local(100), stored("b@example.com", 100)])))
    }

    func testCandidatesSkipRateLimitedAndErrored() {
        var limited = stored("b@example.com", 10)
        limited.rateLimited = true
        limited.staleNote = "429로 인해 지연됨 · 재시도 10분 뒤"
        var errored = stored("c@example.com", 10)
        errored.lastError = "boom"
        let ok = stored("d@example.com", 50)
        let noRefresh = stored("e@example.com", 5)
        let picked = RollingEngine.candidates(
            states: [local(96), limited, errored, noRefresh, ok],
            activeEmail: "a@example.com",
            hasRefreshToken: { $0.email != "e@example.com" })
        XCTAssertEqual(picked.map(\.account.email), ["d@example.com"])
    }
}
