import Foundation

// bash tests/swift/event-tracker.sh。永続化・認証・通信はすべてメモリ内の代用品。
@MainActor final class UserDefaults {
    static let standard = UserDefaults()
    private var values: [String: Any] = [:]
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values[key] = nil }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    var events: [[String: String]] {
        get {
            guard let data = data(forKey: "pendingEvents") else { return [] }
            return try! JSONDecoder().decode([[String: String]].self, from: data)
        }
        set { set(try! JSONEncoder().encode(newValue), forKey: "pendingEvents") }
    }
}

@MainActor final class Auth {
    struct User { let uid: String }
    private static let instance = Auth()
    static func auth() -> Auth { instance }
    var currentUser: User? = User(uid: "first")
}

@MainActor enum StelliseAPI {
    static var calls = 0
    static var duringAuth: (() async -> Void)?
    static var authenticated = true
    static func authorizedRequest(path: String, method: String, for uid: String) async -> URLRequest? {
        precondition(uid == Auth.auth().currentUser?.uid)
        calls += 1
        let hook = duringAuth
        duringAuth = nil
        await hook?()
        precondition(path == "/event" && method == "POST")
        var request = URLRequest(url: URL(string: "https://example.invalid/event")!)
        if authenticated { request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization") }
        return request
    }
}

@MainActor final class URLSession {
    static let shared = URLSession()
    var status = 200
    var batches: [[[String: String]]] = []
    var duringUpload: (() async -> Void)?
    var cancelled = false
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let body = try JSONDecoder().decode([String: [[String: String]]].self, from: request.httpBody!)
        precondition(body.count == 1)
        batches.append(body["events"]!)
        let result = status
        let hook = duringUpload
        duringUpload = nil
        await hook?()
        // 中断されても、古い成功応答が遅れて届く場合を再現する。
        if Task.isCancelled { cancelled = true }
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: result, httpVersion: nil, headerFields: nil)!)
    }
}

func debugLog(_ message: String) {}

@MainActor func testEventTracker() async {
    let tracker = EventTracker.shared
    let store = UserDefaults.standard
    let session = URLSession.shared
    let first = ["name": "app_open", "at": "2026-01-01T00:00:00Z"]
    let last = ["name": "morning_viewed", "at": "2026-01-01T00:00:00Z"]
    var failed = 0
    func check(_ ok: Bool, _ label: String) {
        print(ok ? "ok   \(label)" : "FAIL \(label)")
        if !ok { failed += 1 }
    }

    await tracker.flush()
    check(StelliseAPI.calls == 0, "空なら認証も送信もしない")
    store.events = [first]
    StelliseAPI.duringAuth = { await tracker.flush() }
    await tracker.flush()
    check(StelliseAPI.calls == 1 && session.batches == [[first]] && store.events.isEmpty,
          "認証待ちの再入でも同じ分を二度送らない")

    session.batches = []
    store.events = [first]
    StelliseAPI.duringAuth = { tracker.deletionPending = true }
    await tracker.flush()
    tracker.trackOncePerDay(.appOpen)
    tracker.track(.departed)
    await tracker.flush()
    check(session.batches.isEmpty && store.events == [first] && store.dictionary(forKey: "dailyEventsSent") == nil,
          "退会中は認証待ちも中断し、送信・追記せず未送信分を保留する")
    tracker.deletionPending = false
    await tracker.flush()
    check(session.batches == [[first]] && store.events.isEmpty, "退会失敗なら保留分を1回だけ再送できる")

    session.batches = []
    store.events = [first]
    StelliseAPI.duringAuth = {
        tracker.reset()
        store.events = [last]
    }
    await tracker.flush()
    check(session.batches.isEmpty && store.events == [last], "認証待ちに削除した分を送らない")

    store.events = [first]
    StelliseAPI.duringAuth = { Auth.auth().currentUser = .init(uid: "second") }
    await tracker.flush()
    check(session.batches.isEmpty, "認証中に利用者が替わったら送信しない")
    tracker.reset()
    store.events = [first]
    StelliseAPI.authenticated = false
    await tracker.flush()
    check(session.batches.isEmpty && store.events == [first], "認証できない分は保留する")
    StelliseAPI.authenticated = true

    session.batches = []
    store.events = [first]
    session.duringUpload = {
        tracker.reset()
        store.events = [last]
        session.status = 503
        await tracker.flush()
    }
    await tracker.flush()
    check(session.cancelled && session.batches == [[first], [last]] && store.events == [last],
          "通信を中断し、削除前の遅い成功応答で新しい未送信分を消さない")
    session.status = 400
    await tracker.flush()
    check(session.batches.last == [last] && store.events.isEmpty, "503は次回再送し、400は取り除く")

    session.status = 200
    let batch = Array(repeating: first, count: 49) + [last]
    store.events = batch + Array(repeating: first, count: 150)
    session.duringUpload = { tracker.track(.departed) }
    await tracker.flush()
    check(session.batches.last == batch, "同時刻の重複を含め先頭50件だけを送る")
    check(store.events.count == 151 && store.events.first == first && store.events.last?["name"] == "departed",
          "200件から送信中に1件増えても、51件目を巻き込まない")

    tracker.reset()
    Auth.auth().currentUser = nil
    tracker.trackOncePerDay(.appOpen)
    tracker.trackOncePerDay(.appOpen)
    check(store.events.count == 1, "同じ日の重複記録を除く")
    tracker.reset()
    check(store.events.isEmpty && store.dictionary(forKey: "dailyEventsSent") == nil, "削除時に日別記録も消す")
    if failed > 0 { exit(1) }
}

await testEventTracker()
