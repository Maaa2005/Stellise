// リポジトリ直下で実行。実装はそのまま、外部サービスの import だけを下の代役に置き換える。
// awk '!/^import (StoreKit|FirebaseAuth)$/' Stellise/SubscriptionManager.swift tests/swift/subscription.swift | swift -
import Foundation

func debugLog(_ message: String) {}
@MainActor final class AppState { var consentSession: UUID? }
@MainActor final class EventTracker {
    enum Name { case purchased }
    static let shared = EventTracker()
    var events: [Name] = []
    func track(_ name: Name) { events.append(name) }
}
enum Clock { static var now = Date(timeIntervalSince1970: 1_900_000_000) }
extension Date { init() { self = Clock.now } }
struct UserDefaults {
    static let standard = UserDefaults()
    func bool(forKey: String) -> Bool { false }
    func set(_ value: Bool, forKey: String) {}
}

typealias AuthStateDidChangeListenerHandle = Int
struct User {
    let uid: String
    var tokenAvailable = true
    var duringToken: (() async -> Void)?
    func getIDToken() async throws -> String {
        await duringToken?()
        guard tokenAvailable else { throw URLError(.notConnectedToInternet) }
        return "fixture"
    }
}
final class Auth {
    static let instance = Auth()
    static func auth() -> Auth { instance }
    var currentUser: User?
    var signIns = 0
    func signInAnonymously(_ completion: (User?, Error?) -> Void) {
        signIns += 1
        currentUser = User(uid: "new")
        completion(currentUser, nil)
    }
    var listener: ((Auth, User?) -> Void)?
    func addStateDidChangeListener(_ listener: @escaping (Auth, User?) -> Void) -> Int {
        self.listener = listener
        return 1
    }
    func removeStateDidChangeListener(_ handle: Int) { listener = nil }
}

enum AppStore { static func sync() async throws { fatalError("unexpected restore") } }
struct Product {
    enum Result { case success(VerificationResult<Transaction>), userCancelled, pending }
    static func products(for ids: [String]) async throws -> [Product] { [] }
    let result: Result
    func purchase() async throws -> Result { result }
}
enum VerificationResult<T> {
    case verified(T), unverified(T, Error)
    var jwsRepresentation: String { "fixture" }
}
struct Transaction {
    enum Kind { case autoRenewable, nonRenewable }
    var productID = ProductID.proMonthly.rawValue
    var productType = Kind.autoRenewable
    var expirationDate: Date?
    var revocationDate: Date?
    var isUpgraded = false
    func finish() async {}
    static var items: [VerificationResult<Transaction>] = []
    static var updates: AsyncStream<VerificationResult<Transaction>> { AsyncStream { $0.finish() } }
    static var currentEntitlements: AsyncStream<VerificationResult<Transaction>> {
        AsyncStream { stream in
            for item in items { stream.yield(item) }
            stream.finish()
        }
    }
}

@MainActor final class URLSession {
    static let shared = URLSession()
    var reply: String?
    var status = 200
    var pauseNext = false
    var pending: CheckedContinuation<Void, Never>?
    var requests: [[String: [String]]] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        precondition(request.url?.path == "/api/v1/sync_entitlement" && request.httpMethod == "POST" &&
                     request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        requests.append(try JSONDecoder().decode([String: [String]].self, from: request.httpBody!))
        let result = reply
        if pauseNext {
            pauseNext = false
            await withCheckedContinuation { pending = $0 }
            pending = nil
        }
        guard let result else { throw URLError(.notConnectedToInternet) }
        return (Data(result.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor func runChecks() async {
    var checks = 0
    func check(_ value: Bool, _ name: String) {
        guard value else { print("FAIL: \(name)"); exit(1) }
        checks += 1
    }
    func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { await Task.yield() }
        check(condition(), "expected async event")
    }
    let start = Clock.now
    func at(_ offset: Double) -> Date { start.addingTimeInterval(offset) }
    func iso(_ offset: Double) -> String { ISO8601DateFormatter().string(from: at(offset)) }
    let trial = #"{"premium":true,"source":"trial","trial_active":true,"trial_ends_at":"\#(iso(100))"}"#
    let paid = #"{"premium":true,"source":"purchase","trial_active":false,"purchase_expires_at":"\#(iso(200))"}"#
    let free = #"{"premium":false,"source":null,"trial_active":false}"#
    let auth = Auth.auth(), http = URLSession.shared
    let state = AppState()
    let manager = SubscriptionManager()
    manager.consentChanged(state)
    check(auth.signIns == 0 && auth.listener == nil, "no anonymous user before consent")
    auth.currentUser = User(uid: "A")
    http.reply = trial
    await manager.updateStatus()
    check(http.requests.isEmpty && !manager.isPremium, "no sync without consent even if already authenticated")
    state.consentSession = UUID()
    manager.consentChanged(state)
    await waitUntil { manager.lastServerSync != nil }
    check(manager.isPremium && manager.isOnTrial && !manager.isPurchased, "trial starts")
    check(http.requests.last == ["signed_transactions": []], "complete empty list is explicit")
    http.reply = nil
    Clock.now = at(99)
    await manager.updateStatus()
    check(manager.isPremium, "same user offline before trial ends")
    Clock.now = at(100)
    check(!manager.isPremium && !manager.isOnTrial, "exact trial boundary without refresh")
    Clock.now = at(101)
    await manager.updateStatus()
    check(!manager.isPremium, "offline after trial")

    http.reply = paid
    await manager.updateStatus()
    check(manager.isPremium && manager.serverSource == "purchase", "server purchase")
    http.status = 503
    Clock.now = at(199)
    await manager.updateStatus()
    check(manager.isPremium, "previously verified purchase before expiry")
    Clock.now = at(200)
    check(!manager.isPremium, "exact server purchase boundary")
    http.status = 200
    http.reply = #"{"premium":true,"source":"purchase","trial_active":false}"#
    await manager.updateStatus()
    check(!manager.isPremium, "missing expiry")

    Clock.now = start
    http.reply = paid
    await manager.updateStatus()
    auth.currentUser = User(uid: "B", tokenAvailable: false)
    check(!manager.isPremium && manager.lastServerSync == nil, "account changed before listener")
    let count = http.requests.count
    await manager.updateStatus()
    check(!manager.isPremium && http.requests.count == count, "no anonymous fallback HTTP request")
    auth.currentUser = User(uid: "B")
    http.pauseNext = true
    let oldUser = Task { await manager.updateStatus() }
    await waitUntil { http.pending != nil }
    auth.currentUser = User(uid: "A")
    http.reply = nil
    await manager.updateStatus()
    http.pending?.resume()
    await oldUser.value
    check(!manager.isPremium && manager.lastServerSync == nil, "response from previous account")

    http.reply = trial
    http.pauseNext = true
    let oldRequest = Task { await manager.updateStatus() }
    await waitUntil { http.pending != nil }
    http.reply = free
    await manager.updateStatus()
    http.pending?.resume()
    await oldRequest.value
    check(!manager.isPremium && manager.trialEndsAt == nil, "out of order responses from same account")

    http.reply = nil
    let first = Transaction(expirationDate: at(100)), last = Transaction(expirationDate: at(200))
    Transaction.items = [.verified(last), .verified(last), .verified(first)]
    await manager.updateStatus()
    Clock.now = at(199)
    check(manager.isPurchased && manager.isPremium, "latest verified StoreKit deadline including duplicates")
    Clock.now = at(200)
    check(!manager.isPurchased && !manager.isPremium, "exact StoreKit boundary")
    Transaction.items = [.verified(Transaction(productID: "other", expirationDate: at(500))),
                         .verified(Transaction(expirationDate: at(500), revocationDate: at(100))), .verified(last)]
    await manager.updateStatus()
    check(!manager.isPurchased && !manager.isPremium, "other, revoked and expired products")
    check(http.requests.last?["signed_transactions"] == ["fixture"], "server checks expiry with its own clock")
    Transaction.items = [.verified(Transaction(expirationDate: nil))]
    await manager.updateStatus()
    check(!manager.isPremium && http.requests.last == [:], "missing StoreKit expiry is not a cancellation")
    Transaction.items = [.unverified(last, URLError(.cannotDecodeContentData))]
    await manager.updateStatus()
    check(http.requests.last == [:], "verification failure does not report cancellation")
    Transaction.items = [.verified(Transaction(expirationDate: at(500)))]
    await manager.updateStatus()
    check(manager.isPurchased, "new StoreKit purchase")
    manager.showTrialEndedOffer = true
    auth.currentUser = nil
    auth.listener?(auth, nil)
    await waitUntil { !manager.showTrialEndedOffer }
    check(!manager.isPremium && !manager.isPurchased && manager.lastServerSync == nil, "sign out")

    let oldListener = auth.listener
    state.consentSession = nil
    manager.consentChanged(state)
    check(auth.listener == nil && auth.signIns == 0, "account deletion must not create a replacement account")
    Clock.now = start
    Transaction.items = []
    http.reply = paid
    state.consentSession = UUID()
    manager.consentChanged(state)
    await waitUntil { manager.lastServerSync != nil }
    check(auth.signIns == 1 && auth.currentUser?.uid == "new" && manager.serverSource == "purchase",
          "next consent creates one new user and only then resumes syncing")
    let sent = http.requests.count
    oldListener?(auth, auth.currentUser)
    for _ in 0..<32 { await Task.yield() }
    check(http.requests.count == sent, "late callback from withdrawn consent cannot start a new sync")

    let product = Product(result: .success(.verified(last)))
    Transaction.items = [.verified(last)]
    await manager.purchase(product)
    check(manager.isPurchased && EventTracker.shared.events == [.purchased], "verified purchase tracked once")
    http.pauseNext = true
    let latePurchase = Task { await manager.purchase(product) }
    await waitUntil { http.pending != nil }
    state.consentSession = nil
    check(!manager.isPremium && !manager.isPurchased && manager.lastServerSync == nil,
          "consent loss hides both entitlements before the view callback")
    state.consentSession = UUID()
    http.pending?.resume()
    await latePurchase.value
    check(!manager.isPremium && manager.lastServerSync == nil && EventTracker.shared.events == [.purchased],
          "same UID with fresh consent cannot receive the old reply or purchase event")
    let beforeToken = http.requests.count
    auth.currentUser = User(uid: "new", duringToken: { state.consentSession = nil })
    await manager.updateStatus()
    check(http.requests.count == beforeToken && !manager.isPremium, "withdrawing while acquiring a token stops the send")
    print("\(checks) subscription checks passed")
}
await runChecks()
