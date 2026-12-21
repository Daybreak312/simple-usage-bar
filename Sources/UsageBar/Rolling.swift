import Foundation

/// Claude 계정 자동 롤링 — 로컬 Claude Code 로그인의 한도(5h/7d/모델 주간)가
/// 임계치(95%)에 닿으면 등록된 다음 Claude 계정으로 키체인 자격증명을 교체한다.
/// 429를 받은 상태면 75%부터 교체하고, 전 계정이 95% 이상이면 활성 계정이
/// 100%에 닿을 때 가장 여유 있는 계정으로 옮긴다.
///
/// 토큰 계보 소유권 프로토콜 (refresh_token_reused 사고 방지):
/// - 활성 계정의 계보는 키체인(Claude Code)이 단독 소유한다. 앱은 로컬 행을
///   직접 리프레시하지 않고, 같은 계정의 저장 행은 섀도 처리되어 폴링에서
///   빠진다 (Poller.isShadowed).
/// - 롤아웃: 키체인의 최신 아이템을 통째로 회수(harvest)해 그 계정의 저장
///   행에 보존한 뒤에만 다음 계정을 키체인에 쓴다 — 계보 유실 불가.
/// - 롤인: 대상 계정을 먼저 리프레시해 유효한 액세스 토큰을 확보·검증하고
///   (교체 직후 claude 실행이 없어도 모니터링이 즉시 동작), 키체인에 쓴
///   순간부터 그 계보의 소유권은 Claude Code로 넘어간다.
@MainActor
enum RollingEngine {
    nonisolated static let threshold: Double = 95
    nonisolated static let cooldown: TimeInterval = 10 * 60
    /// 활성 계정이 429를 받았을 때 교체로 넘어가는 지표 하한.
    nonisolated static let rateLimitTrip: Double = 75
    /// 훅 한도 도달 기록을 유효하게 보는 시간.
    nonisolated static let limitHitWindow: TimeInterval = 15 * 60

    private(set) static var lastRollAt: Date?
    private static var notifiedExhausted = false

    /// 롤링 판단 지표: max(5h, 7d, 모델 주간 최대).
    static func trip(_ snap: UsageSnapshot?) -> Double? {
        guard let snap else { return nil }
        return [snap.fiveHour?.percent, snap.sevenDay?.percent, snap.modelWeeklyMax]
            .compactMap { $0 }.max()
    }

    /// 판단용 지표: 초기화 시각(resetsAt)이 이미 지난 5h/7d 창은 뺀다 —
    /// 429가 이어져 스냅샷이 갱신되지 않아도 초기화된 창의 옛 값으로 판단하지
    /// 않도록. 모델 주간 값은 초기화 시각을 몰라 그대로 쓴다.
    static func liveTrip(_ snap: UsageSnapshot?, now: Date) -> Double? {
        guard let snap else { return nil }
        let live: (WindowUsage?) -> Double? = { w in
            guard let w else { return nil }
            if let r = w.resetsAt, r <= now { return 0 }
            return w.percent
        }
        return [live(snap.fiveHour), live(snap.sevenDay), snap.modelWeeklyMax]
            .compactMap { $0 }.max()
    }

    /// 지표를 사람이 읽을 형태로 ("5h 96%" 등).
    static func tripName(_ snap: UsageSnapshot?) -> String {
        guard let snap else { return "?" }
        var best: (name: String, pct: Double) = ("?", -1)
        if let p = snap.fiveHour?.percent, p > best.pct { best = ("5h", p) }
        if let p = snap.sevenDay?.percent, p > best.pct { best = ("7d", p) }
        if let p = snap.modelWeeklyMax, p > best.pct { best = ("주간", p) }
        return "\(best.name) \(Int(best.pct))%"
    }

    /// 롤링 판단 결과.
    enum Decision {
        case stay
        case roll(to: AccountState, reason: String)
        /// 옮겨 갈 계정이 없음 — 알림만.
        case exhausted(reason: String)
    }

    /// 순수 판단 (쿨다운·설정 제외). 규칙:
    /// 1) 활성 계정이 429이고 마지막 지표가 75% 이상 → 임계 미만 후보로 교체.
    /// 2) 정상 조회 지표가 95% 이상 → 임계 미만 후보로 교체.
    /// 3) 후보가 없어도 활성 계정이 실제 100%에 닿으면 100% 미만 계정 중
    ///    지표가 가장 낮은 계정으로 교체 (전 계정 95% 이상일 때의 마지막 수단).
    /// 4) Claude Code 훅의 한도 도달 기록(`limitHitAt`)이 마지막 교체 뒤·15분 안이고
    ///    로컬 지표가 75% 이상이면 실제 100%로 본다. 75% 미만이면 다른 토큰을
    ///    쓴 프로세스의 기록일 수 있어 무시한다.
    static func decide(
        states: [AccountState], now: Date = Date(), limitHitAt: Date? = nil,
        lastRollAt: Date? = nil, hasRefreshToken: (Account) -> Bool
    ) -> Decision {
        guard let local = states.first(where: {
                  $0.account.provider == .claude && $0.account.kind == .localClaudeCLI
              }),
              local.lastError == nil,
              let observed = liveTrip(local.snapshot, now: now) else { return .stay }

        let hitFresh = limitHitAt.map { hit in
            now.timeIntervalSince(hit) <= limitHitWindow && (lastRollAt.map { hit > $0 } ?? true)
        } ?? false
        let limitHit = hitFresh && observed >= rateLimitTrip
        let t = limitHit ? 100 : observed

        let activeEmail = local.account.email
        let reason: String
        if limitHit {
            reason = "한도 도달(훅) · \(tripName(local.snapshot))"
        } else if local.rateLimited {
            guard t >= rateLimitTrip else { return .stay }
            reason = "429 · \(tripName(local.snapshot))"
        } else {
            guard local.staleNote == nil, t >= threshold else { return .stay }
            reason = tripName(local.snapshot)
        }

        if let target = candidates(states: states, activeEmail: activeEmail, now: now,
                                   hasRefreshToken: hasRefreshToken).first {
            return .roll(to: target, reason: reason)
        }
        // 429여도 마지막 스냅샷이 이미 100%면 실제 도달로 본다 — 한도에 닿은
        // 계정은 조회도 429를 받기 쉬워 다음 정상 조회를 기다리면 늦는다.
        if t >= 100,
           let target = candidates(states: states, activeEmail: activeEmail, below: 100,
                                   now: now, hasRefreshToken: hasRefreshToken)
               .enumerated()
               .min(by: { l, r in
                   let lt = liveTrip(l.element.snapshot, now: now) ?? 100
                   let rt = liveTrip(r.element.snapshot, now: now) ?? 100
                   return lt != rt ? lt < rt : l.offset < r.offset
               })?.element {
            return .roll(to: target, reason: "\(reason) · 전 계정 \(Int(threshold))%↑")
        }
        return .exhausted(reason: reason)
    }

    /// Poller가 매 갱신 주기 끝에 호출. 실제로 롤링했으면 true.
    static func evaluate(
        states: [AccountState], store: AccountStore, limitHitAt: Date? = nil
    ) async -> Bool {
        guard SettingsStore.shared.load().autoRoll == true else { return false }
        if let last = lastRollAt, Date().timeIntervalSince(last) < cooldown { return false }

        let activeEmail = states.first(where: {
            $0.account.provider == .claude && $0.account.kind == .localClaudeCLI
        })?.account.email
        switch decide(states: states, limitHitAt: limitHitAt, lastRollAt: lastRollAt,
                      hasRefreshToken: {
            store.secrets(for: $0.id)?.refreshToken != nil
        }) {
        case .stay:
            notifiedExhausted = false
            return false
        case .exhausted(let reason):
            if !notifiedExhausted {
                notifiedExhausted = true
                let header = "[!] 계정 롤링 불가 - 전 계정 한도 임박 (\(reason))"
                LocalNotifier.send(
                    title: header,
                    body: "등록된 모든 Claude 계정이 \(Int(threshold))% 이상입니다. 활성 계정이 100%에 닿으면 가장 여유 있는 계정으로 교체합니다.")
                if !SettingsStore.shared.load().isEmpty {
                    _ = await AlertSender.send(header: header, states: states)
                }
            }
            return false
        case .roll(let target, let reason):
            do {
                try await roll(to: target.account, states: states, store: store,
                               reason: reason, from: activeEmail)
                return true
            } catch {
                LocalNotifier.send(title: "[!] 계정 롤링 실패", body: error.localizedDescription)
                return false
            }
        }
    }

    /// 롤링 후보: 우선순위(낮을수록 우선) → 같은 순위면 등록 순서.
    /// 활성 계정 제외, 리프레시 토큰 보유, 마지막 조회가 정상(429 지연 아님)이며
    /// 지표가 `below` 미만인 Claude 계정만.
    static func candidates(
        states: [AccountState], activeEmail: String, below: Double = threshold,
        now: Date = Date(), hasRefreshToken: (Account) -> Bool
    ) -> [AccountState] {
        states.enumerated()
            .filter { _, s in
                s.account.provider == .claude
                    && s.account.kind == .storedToken
                    && s.account.email.caseInsensitiveCompare(activeEmail) != .orderedSame
                    && s.lastError == nil
                    && s.staleNote == nil
                    && !s.rateLimited
                    && (liveTrip(s.snapshot, now: now).map { $0 < below } ?? false)
                    && hasRefreshToken(s.account)
            }
            .sorted { l, r in
                l.element.account.priority != r.element.account.priority
                    ? l.element.account.priority < r.element.account.priority
                    : l.offset < r.offset
            }
            .map(\.element)
    }

    /// 실제 교체. 순서가 곧 안전장치: 회수 → 대상 리프레시·검증 → 키체인
    /// 쓰기 → 읽기 재검증(불일치 시 원복). 키체인은 검증이 끝나기 전엔
    /// 건드리지 않는다.
    static func roll(to target: Account, states: [AccountState], store: AccountStore,
                     reason: String, from activeEmail: String?) async throws {
        // 1) 현 활성 계보 회수. 이메일을 특정 못 하면 계보 보존이 불가능하므로
        //    롤링 자체를 중단한다 (덮어쓰는 순간 그 계정 재로그인 필요해짐).
        let current = try? ClaudeProvider.readLocalCLIItem()
        var fromEmail = activeEmail
        if let current {
            if fromEmail == nil, let token = current.oauth["accessToken"] as? String {
                fromEmail = try? await ClaudeProvider()
                    .resolveLabel(secrets: AccountSecrets(accessToken: token))
            }
            guard let email = fromEmail else {
                throw UsageBarError.invalidCredentials("활성 계정 식별 실패 — 계보 보존이 안 되므로 롤링 중단")
            }
            try harvest(email: email, item: current, store: store)
        }

        // 2) 대상 리프레시(회전 즉시 영속화) + 사용량 엔드포인트로 실검증.
        guard var secrets = store.secrets(for: target.id) else {
            throw UsageBarError.invalidCredentials("대상 계정의 저장된 토큰 없음")
        }
        secrets = try await ClaudeOAuth.refresh(secrets)
        try store.updateSecrets(for: target.id, secrets)
        _ = try await ClaudeProvider().probe(secrets: secrets)

        // 3) 키체인 교체 + 읽기 재검증.
        let item = buildItem(secrets: secrets,
                             template: secrets.claudeKeychainItem,
                             fallbackTemplate: current?.raw)
        try ClaudeProvider.writeLocalCLIItem(raw: item)
        let back = try ClaudeProvider.readLocalCLIItem()
        guard (back.oauth["accessToken"] as? String) == secrets.accessToken else {
            if let current { try? ClaudeProvider.writeLocalCLIItem(raw: current.raw) }
            throw UsageBarError.invalidCredentials("키체인 재확인 불일치 — 이전 상태로 원복함")
        }

        lastRollAt = Date()
        notifiedExhausted = false
        // 교체 확정 후에만 기록 (실패·원복 경로는 위에서 throw로 빠져나감).
        RollHistoryStore.shared.record(from: fromEmail, to: target.email, reason: reason)

        let header = "[>] 계정 롤링: \(activeEmail ?? "?") → \(target.email) (\(reason))"
        LocalNotifier.send(title: header, body: "Claude Code 로그인이 교체되었습니다.")
        if !SettingsStore.shared.load().isEmpty {
            _ = await AlertSender.send(header: header, states: states)
        }
    }

    /// 키체인 아이템을 해당 이메일의 저장 행으로 회수. 행이 없으면 생성 —
    /// 이 자동 생성이 "키체인에만 존재하던 계정"의 계보 유실을 막는다.
    static func harvest(
        email: String, item: (raw: String, oauth: [String: Any]), store: AccountStore
    ) throws {
        let existing = store.loadAccounts().first {
            $0.provider == .claude && $0.kind == .storedToken
                && $0.email.caseInsensitiveCompare(email) == .orderedSame
        }
        var secrets = existing.flatMap { store.secrets(for: $0.id) } ?? AccountSecrets()
        secrets.accessToken = item.oauth["accessToken"] as? String ?? secrets.accessToken
        secrets.refreshToken = item.oauth["refreshToken"] as? String ?? secrets.refreshToken
        if let ms = (item.oauth["expiresAt"] as? NSNumber)?.int64Value {
            secrets.expiresAtMs = ms
        }
        secrets.scopes = item.oauth["scopes"] as? [String] ?? secrets.scopes
        secrets.claudeKeychainItem = item.raw
        if let existing {
            try store.updateSecrets(for: existing.id, secrets)
        } else {
            try store.add(
                Account(provider: .claude, kind: .storedToken, label: email),
                secrets: secrets)
        }
    }

    /// 키체인 아이템 JSON 합성. 회수해둔 원본(template)이 있으면 그 구조에 새
    /// 토큰만 갈아끼우고, 없으면 현재 아이템을 틀로 삼는다. 틀에서 못 채우는
    /// 계정 고유 필드(subscriptionType 등)는 다음 claude 자체 리프레시가
    /// 권위 있는 값으로 교정한다.
    static func buildItem(
        secrets: AccountSecrets, template: String?, fallbackTemplate: String?
    ) -> String {
        var oauth: [String: Any] = [:]
        for t in [template, fallbackTemplate] {
            if let t,
               let json = try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any],
               let o = json["claudeAiOauth"] as? [String: Any] {
                oauth = o
                break
            }
        }
        oauth["accessToken"] = secrets.accessToken ?? ""
        oauth["refreshToken"] = secrets.refreshToken ?? ""
        oauth["expiresAt"] = NSNumber(value: secrets.expiresAtMs ?? 0)
        oauth["scopes"] = secrets.scopes ?? ClaudeOAuth.legacyScopes
        let root = ["claudeAiOauth": oauth]
        guard let data = try? JSONSerialization.data(withJSONObject: root),
              let raw = String(data: data, encoding: .utf8) else {
            return ""
        }
        return raw
    }
}
