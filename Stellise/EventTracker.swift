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
    private var activeFlush: Task<Void, Never>?
    private var evictedDuringUpload = 0
    private let isoFormatter = ISO8601DateFormatter()

    private init() {}

    // 削除中の送信でサーバーの履歴を作り直さない。失敗に備え端末の未送信分は残す。
    var deletionPending = false {
        didSet { if deletionPending { cancelFlush() } }
    }

    /// 記録して、すぐに送れるなら送る
    func track(_ name: Name) {
        guard !deletionPending else { return }
        var pending = loadPending()
        pending.append(Pending(name: name.rawValue, at: isoFormatter.string(from: Date())))
        // 長く圏外でも端末を圧迫しないよう、古いものから捨てる
        if pending.count > maxPending {
            let excess = pending.count - maxPending
            pending.removeFirst(excess)
            if activeFlush != nil { evictedDuringUpload += excess }
        }
        savePending(pending)
        Task { await flush() }
    }

    /// 同じ日に何度起きても1回だけ送る（「その日アクティブだったか」を見るだけのもの）
    func trackOncePerDay(_ name: Name) {
        guard !deletionPending else { return }
        let today = Self.dayKey(Date())
        var sent = UserDefaults.standard.dictionary(forKey: dailySentKey) as? [String: String] ?? [:]
        guard sent[name.rawValue] != today else { return }
        sent[name.rawValue] = today
        UserDefaults.standard.set(sent, forKey: dailySentKey)
        track(name)
    }

    /// 溜まっている分を送る。失敗したら次の機会にもう一度
    func flush() async {
        guard !deletionPending, activeFlush == nil, let uid = Auth.auth().currentUser?.uid, !loadPending().isEmpty else { return }
        // 認証待ちも送信中に含める。reset 後に始まった別の送信は解除しない。
        let task = Task { await sendBatch(for: uid) }
        activeFlush = task
        await task.value
        if activeFlush == task { activeFlush = nil }
    }

    private func sendBatch(for uid: String) async {
        guard !Task.isCancelled,
              var request = await StelliseAPI.authorizedRequest(path: "/event", method: "POST", for: uid),
              !Task.isCancelled, Auth.auth().currentUser?.uid == uid,
              request.value(forHTTPHeaderField: "Authorization") != nil else { return }
        let batch = Array(loadPending().prefix(50))
        guard !batch.isEmpty, let body = try? JSONEncoder().encode(["events": batch]) else { return }
        evictedDuringUpload = 0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            // 200 は受け付け済み、400 は送り直しても通らない中身なので、どちらも端末から消す
            guard !Task.isCancelled, status == 200 || status == 400 else { return }
            // 通信中に上限から押し出された分は二重に消さない。同時刻・同じ種類でも区別する。
            let remaining = max(0, batch.count - evictedDuringUpload)
            var pending = loadPending()
            pending.removeFirst(min(remaining, pending.count))
            savePending(pending)
        } catch {
            guard !Task.isCancelled else { return }
            debugLog("⚠️ イベント送信に失敗（次回また送る）: \(error.localizedDescription)")
        }
    }

    private func cancelFlush() {
        activeFlush?.cancel()
        activeFlush = nil
    }

    /// アカウント削除のときに、端末に残っている未送信分も消す
    func reset() {
        cancelFlush()
        deletionPending = false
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
