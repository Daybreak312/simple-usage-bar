import Foundation

/// Headless commands so the whole pipeline is testable without the GUI:
///   usagebar check                     — fetch all accounts, print a table
///   usagebar list                      — list registered accounts
///   usagebar add-claude                — token from stdin (claude setup-token)
///   usagebar add-claude --from-local-cli — piggyback on local Claude Code login
///   usagebar add-codex <auth.json path | -> — import a codex auth.json
///   usagebar remove <uuid-prefix>      — remove an account
///   usagebar stats [--days N] …        — Mac-wide usage ledger (tokens + API 환산 비용)
enum CLI {
    static func shouldRun(_ args: [String]) -> Bool {
        guard args.count > 1 else { return false }
        return ["check", "list", "add-claude", "add-codex", "remove", "roll", "priority", "update", "webhook", "notify", "parse-codex", "stats", "hook", "help", "--help"]
            .contains(args[1])
    }

    static func run(_ args: [String]) async -> Int32 {
        let store = AccountStore.shared
        switch args[1] {
        case "help", "--help":
            print(usage)
            return 0

        case "list":
            let accounts = store.loadAccounts()
            for a in accounts {
                // 로컬 행의 우선순위는 그 이메일의 저장 행 값을 프록시로 표시.
                var shown = a.priority
                if a.kind == .localClaudeCLI,
                   let stored = accounts.first(where: {
                       $0.provider == .claude && $0.kind == .storedToken
                           && $0.email.caseInsensitiveCompare(a.email) == .orderedSame
                   }) {
                    shown = stored.priority
                }
                let prio = shown == 1 ? "" : "  [P\(shown)]"
                print("\(a.id.uuidString.prefix(8))  \(a.provider.displayName.padding(toLength: 7, withPad: " ", startingAt: 0))  \(a.kind.rawValue.padding(toLength: 15, withPad: " ", startingAt: 0))  \(a.label)\(prio)")
            }
            return 0

        case "priority":
            // usagebar priority <email|uuid접두어> <1-9> — 낮을수록 우선, 1이 기본.
            guard args.count > 3, let p = Int(args[3]), (1...9).contains(p) else {
                print("사용법: usagebar priority <email|uuid접두어> <1-9>")
                return 1
            }
            let key = args[2].lowercased()
            var matches = store.loadAccounts().filter {
                $0.id.uuidString.lowercased().hasPrefix(key)
                    || $0.email.lowercased() == key
            }
            // 같은 이메일의 로컬 행 + 저장 행이 함께 걸리면 저장 행이 대상.
            if matches.count > 1 {
                let stored = matches.filter { $0.kind == .storedToken }
                if stored.count == 1 { matches = stored }
            }
            guard matches.count == 1 else {
                print(matches.isEmpty ? "일치하는 계정 없음" : "대상이 모호함 (\(matches.count)개 일치)")
                return 1
            }
            do {
                var target = matches[0]
                if target.kind == .localClaudeCLI {
                    // 우선순위는 계정(이메일)에 속한다 — 로컬 행 지정 시 그
                    // 이메일의 저장 행으로 넘기고, 없으면 자리표시 행 생성.
                    if let stored = store.loadAccounts().first(where: {
                        $0.provider == .claude && $0.kind == .storedToken
                            && $0.email.caseInsensitiveCompare(target.email) == .orderedSame
                    }) {
                        target = stored
                    } else {
                        let placeholder = Account(
                            provider: .claude, kind: .storedToken, label: target.email)
                        try store.add(placeholder, secrets: AccountSecrets())
                        target = placeholder
                    }
                }
                try store.updatePriority(for: target.id, p == 1 ? nil : p)
                print("우선순위 변경: \(target.label) → \(p)")
                return 0
            } catch {
                print("실패: \(error.localizedDescription)")
                return 1
            }

        case "add-claude":
            do {
                if args.contains("--from-local-cli") {
                    let token = try ClaudeProvider.readLocalCLIToken()
                    let email = try await ClaudeProvider()
                        .resolveLabel(secrets: AccountSecrets(accessToken: token))
                    let account = Account(provider: .claude, kind: .localClaudeCLI, label: "\(email) (로컬)")
                    try store.add(account, secrets: AccountSecrets())
                    print("추가됨: Claude \(account.label) [로컬 keychain 연동]")
                } else if args.contains("--oauth") {
                    let session = ClaudeOAuth.begin()
                    print("아래 URL을 브라우저에서 열어 등록할 계정으로 승인해 주세요 (다른 계정은 시크릿 창):")
                    print(session.url.absoluteString)
                    FileHandle.standardError.write(Data("\n승인 코드 (code#state): ".utf8))
                    guard let code = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !code.isEmpty else {
                        print("코드가 비어 있음"); return 1
                    }
                    let (initial, email) = try await ClaudeOAuth.exchange(pasted: code, session: session)
                    let (_, secrets) = try await ClaudeProvider().probe(secrets: initial)
                    var label = value(of: "--label", in: args) ?? email
                    if label == nil {
                        label = try? await ClaudeProvider().resolveLabel(secrets: secrets)
                    }
                    let account = Account(
                        provider: .claude, kind: .storedToken, label: label ?? "claude")
                    try store.add(account, secrets: secrets)
                    print("추가됨: Claude \(account.label)")
                } else {
                    FileHandle.standardError.write(Data("sk-ant-oat01-… 토큰 입력 후 엔터: ".utf8))
                    guard let token = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !token.isEmpty else {
                        print("토큰이 비어 있음"); return 1
                    }
                    let secrets = AccountSecrets(accessToken: token)
                    // usage 스코프 검증이 먼저 — setup-token은 profile 스코프가 없을 수 있음.
                    _ = try await ClaudeProvider().probe(secrets: secrets)
                    var label = value(of: "--label", in: args)
                    if label == nil {
                        label = try? await ClaudeProvider().resolveLabel(secrets: secrets)
                    }
                    if label == nil {
                        print("usage 조회 성공. 프로필 권한이 없는 토큰이라 이메일 자동 조회 불가 — --label <이메일>로 다시 실행해 주세요")
                        return 1
                    }
                    let account = Account(provider: .claude, kind: .storedToken, label: label!)
                    try store.add(account, secrets: secrets)
                    print("추가됨: Claude \(label!)")
                }
                return 0
            } catch {
                print("실패: \(error.localizedDescription)"); return 1
            }

        case "add-codex":
            do {
                guard args.count > 2 else { print("auth.json 경로 필요 (또는 - 로 stdin)"); return 1 }
                let text: String
                if args[2] == "-" {
                    text = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
                } else {
                    text = try String(contentsOfFile: args[2], encoding: .utf8)
                }
                let secrets = try CodexProvider.secretsFromAuthJSON(text)
                let email = try await CodexProvider().resolveLabel(secrets: secrets)
                let account = Account(provider: .codex, kind: .storedToken, label: email)
                try store.add(account, secrets: secrets)
                print("추가됨: Codex \(email)")
                return 0
            } catch {
                print("실패: \(error.localizedDescription)"); return 1
            }

        case "remove":
            guard args.count > 2 else { print("uuid 접두어 필요"); return 1 }
            let prefix = args[2].lowercased()
            let matches = store.loadAccounts().filter {
                $0.id.uuidString.lowercased().hasPrefix(prefix)
            }
            guard matches.count == 1 else {
                print(matches.isEmpty ? "일치하는 계정 없음" : "접두어가 모호함 (\(matches.count)개 일치)")
                return 1
            }
            do {
                try store.remove(id: matches[0].id)
                print("제거됨: \(matches[0].label)")
                return 0
            } catch {
                print("실패: \(error.localizedDescription)"); return 1
            }

        case "notify":
            // update.sh 등 외부에서 앱 명의로 네이티브 알림을 쏘는 통로.
            let title = args.count > 2 ? args[2] : "SimpleUsageBar"
            let body = args.count > 3 ? args[3] : ""
            LocalNotifier.send(title: title, body: body)
            // UN 전달이 비동기라 프로세스가 바로 죽으면 유실됨 — 잠깐 대기.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            return 0

        case "hook":
            // usagebar hook print — Claude Code 관리 설정 드롭인(한도 도달 기록 훅).
            guard args.count > 2, args[2] == "print" else {
                print("사용법: usagebar hook print")
                return 1
            }
            print(LimitHitStore.managedSettingsJSON())
            FileHandle.standardError.write(Data("""
            # 설치(관리자 권한, 모든 claude 호출에 적용):
            #   usagebar hook print | sudo tee "\(LimitHitStore.dropInDirectory)/\(LimitHitStore.dropInName)" >/dev/null
            # 기록 파일: ~/Library/Application Support/UsageBar/claude/\(LimitHitStore.fileName)

            """.utf8))
            return 0

        case "update":
            guard let repo = UpdateChecker.repoPath() else {
                print("레포 경로를 못 찾음 — defaults write dev.daybreak.usagebar repoPath <경로>")
                return 1
            }
            print("업데이트 실행 (로그: /tmp/usagebar-update.log)")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = ["\(repo)/scripts/update.sh"]
            try? proc.run()
            proc.waitUntilExit()
            let ok = proc.terminationStatus == 0
            print(ok ? "완료 — 앱이 재시작됨" : "실패 — 로그 확인: tail /tmp/usagebar-update.log")
            return ok ? 0 : 1

        case "stats":
            return StatsCommand.run(args)

        case "parse-codex":
            // wham/usage 응답 JSON(stdin)을 실제 파서에 통과시켜 창 배치를 확인.
            // 표시가 이상할 때 원본 응답만 받아오면 매핑을 재현해볼 수 있다.
            let data = FileHandle.standardInput.readDataToEndOfFile()
            do {
                let snap = try CodexProvider.parseUsage(data)
                let fmt = DateFormatter()
                fmt.dateFormat = "MM-dd HH:mm"
                func line(_ name: String, _ w: WindowUsage?) {
                    guard let w else { print("\(name)  —"); return }
                    let reset = w.resetsAt.map { "  (리셋 \(fmt.string(from: $0)))" } ?? ""
                    print("\(name)  \(Int(w.percent.rounded()))% 사용\(reset)")
                }
                line("5h", snap.fiveHour)
                line("7d", snap.sevenDay)
                if !snap.details.isEmpty { print(snap.details.joined(separator: " · ")) }
                return 0
            } catch {
                print("파싱 실패: \(error.localizedDescription)")
                return 1
            }

        case "check":
            let (board, failed) = await fetchBoard(store)
            guard !board.isEmpty else {
                print("등록된 계정 없음 — usagebar add-claude / add-codex로 먼저 등록해 주세요")
                return 1
            }
            print(TUIFormat.board(visible(board)))
            return failed ? 2 : 0

        case "roll":
            // Claude Code 키체인 로그인을 다른 등록 계정으로 교체.
            //   usagebar roll [--to <email>] [--dry-run]
            // --to 없이 실행하면 자동 롤링과 같은 후보 선정 로직을 따른다.
            let (board, _) = await fetchBoard(store)
            guard let local = board.first(where: {
                $0.account.provider == .claude && $0.account.kind == .localClaudeCLI
            }) else {
                print("로컬 Claude Code 계정 행이 없음 — 팝오버의 '로컬 자동 감지'로 먼저 등록해 주세요")
                return 1
            }
            let active = local.account.email
            let target: AccountState?
            if let to = value(of: "--to", in: args) {
                guard let found = board.first(where: {
                    $0.account.provider == .claude && $0.account.kind == .storedToken
                        && $0.account.email.caseInsensitiveCompare(to) == .orderedSame
                }) else {
                    print("'\(to)' 계정이 등록돼 있지 않음 (usagebar list로 확인)")
                    return 1
                }
                if found.account.email.caseInsensitiveCompare(active) == .orderedSame {
                    print("'\(to)'는 이미 활성 계정")
                    return 1
                }
                target = found
            } else {
                target = await RollingEngine.candidates(
                    states: board, activeEmail: active,
                    hasRefreshToken: { store.secrets(for: $0.id)?.refreshToken != nil }).first
            }
            guard let target else {
                print("교체할 후보 없음 — 전 계정 지표 \(Int(RollingEngine.threshold))% 이상이거나 리프레시 토큰 미보유")
                return 1
            }
            let localTrip = await RollingEngine.tripName(local.snapshot)
            let targetTrip = await RollingEngine.tripName(target.snapshot)
            print("활성: \(active) [\(localTrip)] → 대상: \(target.account.email) [\(targetTrip)]")
            if args.contains("--dry-run") {
                print("(dry-run — 변경 없음)")
                return 0
            }
            do {
                try await RollingEngine.roll(
                    to: target.account, states: visible(board), store: store,
                    reason: "수동 (\(localTrip))", from: active)
                print("교체 완료 — Claude Code 활성 계정: \(target.account.email)")
                print("GUI 앱이 떠 있으면 다음 폴링에서 자동 반영됨")
                return 0
            } catch {
                print("실패: \(error.localizedDescription)")
                return 1
            }

        case "webhook":
            guard args.count > 2 else {
                print("usagebar webhook slack|discord <url> | clear | show | test")
                return 1
            }
            var settings = SettingsStore.shared.load()
            switch args[2] {
            case "slack", "discord":
                guard args.count > 3 else { print("URL 필요"); return 1 }
                if args[2] == "slack" { settings.slackURL = args[3] }
                else { settings.discordURL = args[3] }
                do {
                    try SettingsStore.shared.save(settings)
                    print("저장됨 (\(args[2]))")
                    return 0
                } catch {
                    print("저장 실패: \(error.localizedDescription)"); return 1
                }
            case "clear":
                try? SettingsStore.shared.save(AppSettings())
                print("웹훅 설정 비움")
                return 0
            case "show":
                print("discord: \(mask(settings.discordURL))")
                print("slack:   \(mask(settings.slackURL))")
                return 0
            case "test":
                guard !settings.isEmpty else { print("웹훅 URL 미등록"); return 1 }
                let (board, _) = await fetchBoard(store)
                let results = await AlertSender.send(
                    header: "[!] 웹훅 테스트 - SimpleUsageBar", states: visible(board))
                var ok = true
                for (target, code) in results {
                    let good = (200...299).contains(code)
                    ok = ok && good
                    print("\(target): \(good ? "전송 성공" : "실패 (HTTP \(code))")")
                }
                return ok ? 0 : 1
            default:
                print("usagebar webhook slack|discord <url> | clear | show | test")
                return 1
            }

        default:
            print(usage)
            return 1
        }
    }

    private static func value(of flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), args.count > idx + 1 else { return nil }
        return args[idx + 1]
    }

    private static func mask(_ url: String) -> String {
        url.isEmpty ? "(없음)" : "\(url.prefix(45))…"
    }

    /// Poller.isShadowed와 같은 규칙: 로컬 로그인과 중복되는 저장 행은 숨김.
    private static func visible(_ board: [AccountState]) -> [AccountState] {
        guard let local = board.first(where: {
            $0.account.provider == .claude && $0.account.kind == .localClaudeCLI
        }) else { return board }
        return board.filter {
            !($0.account.provider == .claude && $0.account.kind == .storedToken
                && $0.account.email.caseInsensitiveCompare(local.account.email) == .orderedSame)
        }
    }

    /// Fetch every account's usage into displayable states (CLI check / webhook test).
    private static func fetchBoard(_ store: AccountStore) async -> ([AccountState], Bool) {
        var board: [AccountState] = []
        var failed = false
        for account in store.loadAccounts() {
            var state = AccountState(account: account)
            do {
                let snapshot = try await provider(for: account.provider)
                    .fetchUsage(account: account, store: store)
                state.snapshot = snapshot
                // Display the identity seen on this fetch; persisting it is
                // the GUI poller's job (single writer for accounts.json).
                if let resolved = snapshot.resolvedLabel {
                    state.account.label = resolved
                }
            } catch {
                state.lastError = error.localizedDescription
                failed = true
            }
            board.append(state)
        }
        return (board, failed)
    }

    private static let usage = """
    SimpleUsageBar — Claude/Codex 사용량 메뉴바 앱

    GUI:  usagebar                (메뉴바 아이콘으로 실행)
    CLI:  usagebar check          현재 등록된 모든 계정의 사용량 출력
          usagebar list           계정 목록
          usagebar add-claude [--oauth | --from-local-cli] [--label <이메일>]
          usagebar add-codex <auth.json | ->
          usagebar remove <uuid-prefix>
          usagebar roll [--to <email>] [--dry-run]   Claude Code 로그인 교체
          usagebar priority <email|uuid접두어> <1-9>  롤링 우선순위 (낮을수록 우선)
          usagebar update          깃허브 pull → 재빌드 → 재설치 → 재시작
          usagebar webhook slack|discord <url> | clear | show | test
          usagebar stats [--days N] [--json] [--refresh]   이 맥의 일별·모델별 토큰과 API 환산 비용
          usagebar parse-codex     wham/usage JSON(stdin) 파싱 결과 확인 (디버그)
          usagebar hook print      한도 도달 기록용 Claude Code 관리 설정 훅 JSON 출력
    """
}
