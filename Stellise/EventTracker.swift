import Foundation
import FirebaseAuth

/// 継続率を測るための匿名イベント（docs/decisions A-8）。
///
/// 送るのは「何が起きたか」と「その日時」だけ。タスク名・場所・睡眠の数値などの中身は送らない。
/// 広告SDKや外部の分析サービスは使わず、自前のサーバー（/api/v1/event）にだけ送る。
/// 圏外のあいだは端末に溜めておき、次に繋がったときにまとめて送る。
@MainActor
final class EventTracker {
    static let shared = EventTracker()

    enum Name: String {
        case appOpen = "app_open"                       // アプリを開いた（1日1回だけ送る）
        case onboardingDone = "onboarding_done"         // 初期設定を終えた
        case nightStarted = "night_started"             // 夜の記録を始めた
        case morningViewed = "morning_viewed"           // 朝のタスク画面を見た（1日1回）
        case tasksAI = "tasks_ai"                       // AI のタスクで朝を組めた
        case tasksFallback = "tasks_fallback"           // AI が使えず、いつもの順番になった
        case departed = "departed"                      // 朝のタスクをすべて終えた
        case paywallViewed = "paywall_viewed"           // Pro の案内を見た
        case purchased = "purchased"                    // Pro を購入した
        case trialEndOfferShown = "trial_end_offer_shown" // 3朝無料の終了後の案内を見た
        case challengeMarked = "challenge_marked"       // 7日チャレンジの印がついた
        case challengeCompleted = "challenge_completed" // 7日チャレンジを完走した
    }

    private struct Pending: Codable {
        let name: String
        let at: String
    }

    private let pendingKey = "pendingEvents"
    private let dailySentKey = "dailyEventsSent"
    private let maxPending = 200
    private var isFlushing = false
    private let isoFormatter = ISO8601DateFormatter()

    private init() {}

    /// 記録して、すぐに送れるなら送る
    func track(_ name: Name) {
        var pending = loadPending()
        pending.append(Pending(name: name.rawValue, at: isoFormatter.string(from: Date())))
        // 長く圏外でも端末を圧迫しないよう、古いものから捨てる
        if pending.count > maxPending {
            pending.removeFirst(pending.count - maxPending)
        }
        savePending(pending)
        Task { await flush() }
    }

    /// 同じ日に何度起きても1回だけ送る（「その日アクティブだったか」を見るだけのもの）
    func trackOncePerDay(_ name: Name) {
        let today = Self.dayKey(Date())
        var sent = UserDefaults.standard.dictionary(forKey: dailySentKey) as? [String: String] ?? [:]
        guard sent[name.rawValue] != today else { return }
        sent[name.rawValue] = today
        UserDefaults.standard.set(sent, forKey: dailySentKey)
        track(name)
    }

    /// 溜まっている分を送る。失敗したら次の機会にもう一度
    func flush() async {
        guard !isFlushing, Auth.auth().currentUser != nil else { return }
        let batch = Array(loadPending().prefix(50))
        guard !batch.isEmpty,
              var request = await StelliseAPI.authorizedRequest(path: "/event", method: "POST"),
              let body = try? JSONEncoder().encode(["events": batch]) else { return }
        isFlushing = true
        defer { isFlushing = false }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            // 200 は受け付け済み、400 は送り直しても通らない中身なので、どちらも端末から消す
            guard status == 200 || status == 400 else { return }
            var pending = loadPending()
            pending.removeFirst(min(batch.count, pending.count))
            savePending(pending)
        } catch {
            debugLog("⚠️ イベント送信に失敗（次回また送る）: \(error.localizedDescription)")
        }
    }

    /// アカウント削除のときに、端末に残っている未送信分も消す
    func reset() {
        UserDefaults.standard.removeObject(forKey: pendingKey)
        UserDefaults.standard.removeObject(forKey: dailySentKey)
    }

    private func loadPending() -> [Pending] {
        guard let data = UserDefaults.standard.data(forKey: pendingKey),
              let list = try? JSONDecoder().decode([Pending].self, from: data) else { return [] }
        return list
    }

    private func savePending(_ list: [Pending]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: pendingKey)
    }

    private static func dayKey(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}
