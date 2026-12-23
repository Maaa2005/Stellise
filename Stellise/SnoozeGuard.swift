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

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey) {
            plan = try? JSONDecoder().decode(SnoozeGuardPlan.self, from: data)
        }
    }

    var isActive: Bool { plan?.isActive(at: Date()) ?? false }

    /// この停止から二度寝防止を始めるべきか（続きの1回や、早起きの確認後の本アラームなら false）
    func shouldStart(alarmKey: String) -> Bool {
        SnoozeGuardPlan.shouldStart(current: plan, alarmKey: alarmKey, now: Date())
    }

    /// 朝のアラームを止めた直後に呼ぶ。通信は一切待たない。
    /// 予約が終わるまで待つので、ロック画面から裏で動いたときも途中で止められない
    func begin(alarmKey: String, departure: Date?, fromLockScreen: Bool) async {
        let now = Date()
        guard SnoozeGuardPlan.shouldStart(current: plan, alarmKey: alarmKey, now: now) else { return }
        let newPlan = SnoozeGuardPlan(startedAt: now, alarmKey: alarmKey,
                                      departure: departure, needsMorningSetup: fromLockScreen)
        plan = newPlan
        save()
        cancelAlarms(from: 0)

        for (index, date) in newPlan.rings.enumerated() {
            // 予約している間に、確認が済んだり出発時刻で減ったりしたら、残りは予約しない
            guard isPlanned(index, startedAt: now) else { break }
            do {
                let alert = AlarmPresentation.Alert(title: "起きていますか？アプリを開いて確認すると止まります")
                let attributes = AlarmAttributes<StelliSeAlarmMetadata>(
                    presentation: AlarmPresentation(alert: alert), tintColor: .orange)
                _ = try await AlarmManager.shared.schedule(
                    id: Self.alarmIDs[index],
                    configuration: AlarmManager.AlarmConfiguration<StelliSeAlarmMetadata>.alarm(
                        schedule: .fixed(date), attributes: attributes))
                if !isPlanned(index, startedAt: now) { cancelAlarms(from: index) }
            } catch {
                debugLog("❌ 二度寝防止: \(index + 1)回目の予約に失敗: \(error.localizedDescription)")
            }
        }
        debugLog("🛡️ 二度寝防止: \(newPlan.rings.count)回分を予約")
    }

    /// 出発時刻が分かった・早まったときに、それより後の分を取り消す
    func trim(after departure: Date) {
        guard var current = plan, current.isActive(at: Date()) else { return }
        let before = current.rings.count
        current.trim(after: departure)
        guard current.rings.count != before else { return }
        plan = current
        save()
        cancelAlarms(from: current.rings.count)
    }

    /// 起きたと確認できた、または「今日はもう鳴らさない」を選んだ
    func finish() {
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
        plan = nil
        UserDefaults.standard.removeObject(forKey: storageKey)
        cancelAlarms(from: 0)
    }

    private func isPlanned(_ index: Int, startedAt: Date) -> Bool {
        guard let plan, plan.startedAt == startedAt, plan.finishedAt == nil else { return false }
        return index < plan.rings.count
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
        let data = SharedDataLoader.loadUserData()
        await SnoozeGuard.shared.begin(
            alarmKey: data?.alarmKey ?? "",
            departure: data.flatMap { AppState.localDeparture(in: $0, calendar: CalendarManager()) },
            fromLockScreen: true)
        return .result()
    }
}
