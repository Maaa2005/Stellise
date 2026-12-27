import Foundation

/// 二度寝防止の「いつ鳴らすか」だけを決める部分（docs/decisions C-13）。
/// 画面にも AlarmKit にも触らないので、Mac 上で単体で試せる（tests/swift/run.sh）
nonisolated struct SnoozeGuardPlan: Codable, Equatable, Sendable {
    /// 最初にアラームを止めてから、何秒おきに鳴らすか
    static let interval: TimeInterval = 5 * 60
    static let maxRings = 5
    /// 最後の1回が鳴ったあとも、しばらくは「確認待ち」として扱う
    static let graceAfterLastRing: TimeInterval = 15 * 60
    /// スマートアラームは設定時刻の30分前から鳴る。早く起きて確認を済ませた人に、
    /// 設定時刻の本アラームでもう一度始めてしまわないための間隔
    static let sameAlarmWindow: TimeInterval = 45 * 60

    let startedAt: Date
    /// どの時刻のアラームに対するものか（"06:45"）
    let alarmKey: String
    private(set) var rings: [Date]
    /// 起きたと確認できた（または今日はやめた）時刻
    private(set) var finishedAt: Date?
    /// ロック画面で止めたので、アプリを開いたときに朝の支度の用意が要る
    var needsMorningSetup: Bool

    init(startedAt: Date, alarmKey: String, departure: Date?, needsMorningSetup: Bool) {
        self.startedAt = startedAt
        self.alarmKey = alarmKey
        self.needsMorningSetup = needsMorningSetup
        rings = (1...Self.maxRings).map { startedAt.addingTimeInterval(Double($0) * Self.interval) }
        if let departure { trim(after: departure) }
    }

    /// 予約候補と、OS が受け付けて実際に予告できる時刻を分ける。
    mutating func takeCandidates() -> [Date] {
        defer { rings = [] }
        return rings
    }

    mutating func confirmRing(at date: Date) {
        guard finishedAt == nil, !rings.contains(date) else { return }
        rings.append(date)
        rings.sort()
    }

    /// 途中の予約に失敗しても、時計の時刻と AlarmKit の番号の対応は変わらない。
    func slotDate(_ index: Int) -> Date {
        startedAt.addingTimeInterval(Double(index + 1) * Self.interval)
    }

    /// 家を出る時刻より後の分を外す。外出先で鳴らさないため。
    /// 止めた時点で過ぎている出発時刻は、今回のものではない（昼寝など）ので使わない
    mutating func trim(after departure: Date) {
        guard departure > startedAt else { return }
        rings.removeAll { $0 > departure }
    }

    mutating func finish(at now: Date) {
        finishedAt = now
    }

    func isActive(at now: Date) -> Bool {
        guard finishedAt == nil, now >= startedAt, let last = rings.last else { return false }
        return now < last.addingTimeInterval(Self.graceAfterLastRing)
    }

    func nextRing(after now: Date) -> Date? {
        guard isActive(at: now) else { return nil }
        return rings.first { $0 > now }
    }

    /// 新しく始めてよいか。二度寝防止のアラームを止めたときに、また1回目から数え直さない
    static func shouldStart(current: SnoozeGuardPlan?, alarmKey: String, now: Date) -> Bool {
        guard let current else { return true }
        if current.isActive(at: now) { return false }
        let elapsed = now.timeIntervalSince(current.startedAt)
        return !(current.alarmKey == alarmKey && elapsed >= 0 && elapsed < sameAlarmWindow)
    }
}
