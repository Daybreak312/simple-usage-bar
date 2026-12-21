import Foundation

/// Claude Code가 구독 한도(429)로 턴을 끝낸 기록(`claude/limit-hits.jsonl`).
///
/// 쓰는 쪽은 앱이 아니라 Claude Code 관리 설정 훅이다 — `StopFailure`
/// (matcher `rate_limit`)가 한 줄 `{"v":1,"ts":<ms>,"error":"rate_limit"}`을
/// 덧붙인다. 관리 설정(`/Library/Application Support/ClaudeCode/managed-settings.d/`)은
/// `--setting-sources`·`--safe-mode`·전용 CLAUDE_CONFIG_DIR와 무관하게 적용돼
/// Prism처럼 사용자 설정을 격리한 호출에서도 돈다(2.1.286 실측).
/// 앱은 15초 틱마다 파일 변경을 보고, 새 기록이면 로컬 계정을 즉시 다시 조회해
/// 롤링을 판단한다(RollingEngine.decide의 limitHitAt).
final class LimitHitStore: @unchecked Sendable {
    static let shared = LimitHitStore()

    static let fileName = "limit-hits.jsonl"
    /// 관리 설정 드롭인 파일 이름(`usagebar hook print` 안내용).
    static let dropInName = "usagebar-limit-hit.json"
    static let dropInDirectory = "/Library/Application Support/ClaudeCode/managed-settings.d"
    /// 파일이 이만큼 길어지면 최근 keepLines 줄만 남긴다.
    static let trimAbove = 500
    static let keepLines = 50

    let url: URL

    init(directory: URL = AppPaths.claudeDirectory) {
        self.url = directory.appendingPathComponent(Self.fileName)
    }

    /// 가장 최근 기록 시각. 파일이 없거나 읽을 줄이 없으면 nil.
    func latest() -> Date? {
        JSONLines.objects(at: url).compactMap { JSONLines.timestamp($0) }.max()
    }

    /// 파일 수정 시각 — 틱마다 전체를 읽지 않으려고 이것부터 본다.
    func modifiedAt() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// 한도에 걸린 동안 실패가 이어지면 줄이 쌓이므로 가끔 앞부분을 버린다.
    func trimIfNeeded() {
        guard JSONLines.lineCount(at: url) > Self.trimAbove,
              let data = try? Data(contentsOf: url) else { return }
        var kept = Data()
        for line in data.split(separator: 0x0A).suffix(Self.keepLines) {
            kept.append(line)
            kept.append(0x0A)
        }
        try? JSONLines.rewrite(kept, to: url)
    }

    /// 훅 명령 — 훅을 실행한 사용자 HOME 아래에 한 줄 추가. 앱 바이너리에
    /// 의존하지 않아 앱 경로가 바뀌어도 그대로 동작한다.
    static let hookCommand =
        #"d="$HOME/Library/Application Support/UsageBar/claude"; mkdir -p "$d" && printf '{"v":1,"ts":%s000,"error":"rate_limit"}\n' "$(date +%s)" >> "$d/limit-hits.jsonl""#

    /// 관리 설정 드롭인 JSON.
    static func managedSettingsJSON() -> String {
        let root: [String: Any] = [
            "hooks": [
                "StopFailure": [
                    ["matcher": "rate_limit",
                     "hooks": [["type": "command", "command": hookCommand]]],
                ],
            ],
        ]
        let data = (try? JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
