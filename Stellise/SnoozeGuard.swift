import Foundation
import SwiftUI
import Combine
import AlarmKit
import AppIntents

/// 二度寝防止。朝のアラームを止めた瞬間に、5分おき・最大5回のアラームをまとめて予約し、
/// 起きたと確認できたら残りを取り消す（docs/decisions C-13）。
///
/// 最初にまとめて予約するのは、以後アプリが一度も動かなくても（閉じる・圏外・再び寝る）鳴るようにするため。
@MainActor
final class SnoozeGuard: ObservableObject {
    static let shared = SnoozeGuard()

    /// 鳴らす順の予約番号。先頭は 1.4 までの二度寝防止と同じ番号（更新前の予約も取り消せるように）
    static let alarmIDs: [UUID] = [
        UUID(uuidString: "B4C8D3E2-F5A6-789B-CDEF-012345678901")!,
        UUID(uuidString: "B4C8D3E2-F5A6-789B-CDEF-012345678902")!,
        UUID(uuidString: "B4C8D3E2-F5A6-789B-CDEF-012345678903")!,
        UUID(uuidString: "B4C8D3E2-F5A6-789B-CDEF-012345678904")!,
        UUID(uuidString: "B4C8D3E2-F5A6-789B-CDEF-012345678905")!
    ]

    @Published private(set) var plan: SnoozeGuardPlan?
    private let storageKey = "snoozeGuardPlan"
    private var candidates: [Date] = []
    private var reservations: Task<Void, Never>?

    func waitForReservations() async {
        await reservations?.value
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey) {
            plan = try? JSONDecoder().decode(SnoozeGuardPlan.self, from: data)
        }
    }

    var isActive: Bool { plan?.isActive(at: Date()) ?? false }

    /// この停止から二度寝防止を始めるべきか（続きの1回や、早起きの確認後の本アラームなら false）
    func shouldStart(alarmKey: String) -> Bool {
        candidates.isEmpty && SnoozeGuardPlan.shouldStart(current: plan, alarmKey: alarmKey, now: Date())
    }

    /// 朝のアラームを止めた直後に呼ぶ。通信は一切待たない。
    /// 予約が終わるまで待つので、ロック画面から裏で動いたときも途中で止められない
    func begin(alarmKey: String, departure: Date?, fromLockScreen: Bool) async {
        let now = Date()
        guard candidates.isEmpty,
              SnoozeGuardPlan.shouldStart(current: plan, alarmKey: alarmKey, now: now) else { return }
        var newPlan = SnoozeGuardPlan(startedAt: now, alarmKey: alarmKey,
                                      departure: departure, needsMorningSetup: fromLockScreen)
        candidates = newPlan.takeCandidates()
        // 0件でも停止と朝の準備待ちは保存する。予告には予約が確定した分だけを載せる。
        plan = newPlan
        save()
        cancelAlarms(from: 0)

        // 同じ固定番号を再利用する前に、取り消した旧予約の完了と後始末を待つ。
        let previous = reservations
        previous?.cancel()
        let task = Task { @MainActor in
            await previous?.value
            guard !Task.isCancelled else { return }
            await reserveCandidates()
        }
        reservations = task
        await task.value
    }

    private func reserveCandidates() async {
        for (index, date) in candidates.enumerated() {
            guard !Task.isCancelled, candidates.contains(date) else { break }
            do {
                let alert = AlarmPresentation.Alert(title: "起きていますか？アプリを開いて確認すると止まります")
                let attributes = AlarmAttributes<StelliSeAlarmMetadata>(
                    presentation: AlarmPresentation(alert: alert), tintColor: .orange)
                _ = try await AlarmManager.shared.schedule(
                    id: Self.alarmIDs[index],
                    configuration: AlarmManager.AlarmConfiguration<StelliSeAlarmMetadata>.alarm(
                        schedule: .fixed(date), attributes: attributes))
                guard !Task.isCancelled, candidates.contains(date) else {
                    cancelAlarms(from: index)
                    break
                }
                plan?.confirmRing(at: date)
                save()
            } catch {
                debugLog("❌ 二度寝防止: \(index + 1)回目の予約に失敗: \(error.localizedDescription)")
            }
        }
        guard !Task.isCancelled else { return }
        candidates = []
        debugLog("🛡️ 二度寝防止: \(plan?.rings.count ?? 0)回分を予約")
    }

    /// 出発時刻が分かった・早まったときに、それより後の分を取り消す
    func trim(after departure: Date) {
        guard var current = plan, departure > current.startedAt,
              current.isActive(at: Date()) || !candidates.isEmpty,
              let firstRemoved = Self.alarmIDs.indices.first(where: { current.slotDate($0) > departure }) else { return }
        candidates.removeAll { $0 > departure }
        current.trim(after: departure)
        plan = current
        save()
        cancelAlarms(from: firstRemoved)
    }

    /// 起きたと確認できた、または「今日はもう鳴らさない」を選んだ
    func finish() {
        reservations?.cancel()
        candidates = []
        plan?.finish(at: Date())
        save()
        cancelAlarms(from: 0)
    }

    func morningSetupDone() {
        guard plan?.needsMorningSetup == true else { return }
        plan?.needsMorningSetup = false
        save()
    }

    /// 今鳴っている分だけを止める（この先の予約は残す）
    func stopRinging() {
        guard let alarms = try? AlarmManager.shared.alarms else { return }
        for alarm in alarms where alarm.state == .alerting && Self.alarmIDs.contains(alarm.id) {
            try? AlarmManager.shared.stop(id: alarm.id)
        }
    }

    /// アカウント削除のとき
    func reset() {
        reservations?.cancel()
        candidates = []
        plan = nil
        UserDefaults.standard.removeObject(forKey: storageKey)
        cancelAlarms(from: 0)
    }

    private func cancelAlarms(from start: Int) {
        guard start < Self.alarmIDs.count else { return }
        for id in Self.alarmIDs[start...] {
            // 鳴っている最中は stop、予約中は cancel で消える。無い番号のエラーは無視してよい
            try? AlarmManager.shared.stop(id: id)
            try? AlarmManager.shared.cancel(id: id)
        }
    }

    private func save() {
        guard let plan, let data = try? JSONEncoder().encode(plan) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}

/// ロック画面で朝のアラームを止めたときに、アプリを開かなくても iPhone が裏で動かす処理。
/// 二度寝する人ほどアプリを開かずに止めるので、二度寝防止はここから始める
struct StopMorningAlarmIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "朝のアラームを止める"
    static var isDiscoverable: Bool = false

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        try? AlarmManager.shared.stop(id: AppState.morningAlarmID)
        guard let data = SharedDataLoader.loadUserData(), data.hasConsented else { return .result() }
        await SnoozeGuard.shared.begin(
            alarmKey: data.alarmKey,
            departure: AppState.localDeparture(in: data, calendar: CalendarManager()),
            fromLockScreen: true)
        return .result()
    }
}
