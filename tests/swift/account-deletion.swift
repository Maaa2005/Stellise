// bash tests/swift/account-deletion.sh で製品の削除処理と一緒に実行する。
var events: [String] = []
func debugLog(_ message: String) {}
final class EventTracker {
    static let shared = EventTracker()
    var deletionPending = false
}

struct User {
    let uid: String
    var token: String? = "fixture"
    var duringToken: (() -> Void)?
    func getIDToken() async throws -> String {
        duringToken?()
        guard let token else { throw URLError(.notConnectedToInternet) }
        return token
    }
}
final class Auth {
    static let instance = Auth()
    static func auth() -> Auth { instance }
    var currentUser: User?
    var signOutFails = false
    func signOut() throws {
        events.append("signOut")
        if signOutFails { throw URLError(.cannotWriteToFile) }
        currentUser = nil
    }
    func signInAnonymously() async throws -> User {
        events.append("newUser")
        let user = User(uid: "new")
        currentUser = user
        return user
    }
}
final class URLSession {
    static let shared = URLSession()
    var status = 200
    var body = #"{"status":"deleted"}"#
    var redirect = false
    var duringRequest: (() async -> Void)?
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        check(request.url?.absoluteString == "https://fixture.invalid/api/v1/delete_account" &&
              request.httpMethod == "DELETE" && request.timeoutInterval == 60 &&
              request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture",
              "authenticated DELETE")
        events.append("request")
        await duringRequest?()
        guard status > 0 else { throw URLError(.timedOut) }
        let url = redirect ? URL(string: "https://fixture.invalid/login")! : request.url!
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

var checks = 0
func check(_ condition: Bool, _ name: String) {
    guard condition else { print("FAIL: \(name)"); exit(1) }
    checks += 1
}
extension SettingsView {
    func finish(_ uid: String = "A") async {
        deleteErrorMessage = nil
        confirm(uid)
        for _ in 0..<1000 where deleteErrorMessage == nil && !appState.needsOnboarding { await Task.yield() }
    }
    func retained(_ expected: [String], _ reason: String) {
        check(deleteErrorMessage != nil && !appState.needsOnboarding && events == expected, reason)
    }
}

let auth = Auth.auth(), http = URLSession.shared
let a = User(uid: "A"), b = User(uid: "B"), deleted = http.body
let view = SettingsView(AppState())
await view.finish()
view.retained([], "authentication lost after confirmation must not clear local data")
view.deleteErrorMessage = nil
view.open()
check(view.deletionUID == nil && view.deleteErrorMessage != nil, "cannot start while signed out")
auth.currentUser = User(uid: "")
view.deleteErrorMessage = nil
view.open()
check(view.deletionUID == nil && view.deleteErrorMessage != nil, "cannot start with an empty UID")
auth.currentUser = a
view.appState.userData.hasConsented = false
await view.finish()
view.retained([], "cannot delete without consent")
view.appState.userData.hasConsented = true
view.open()
check(view.deletionUID == "A" && events.isEmpty, "opening the dialog does not delete anything")
auth.currentUser = b
await view.finish(view.deletionUID!)
view.retained([], "account changed while the confirmation was open")
for token in [nil, ""] as [String?] {
    auth.currentUser = User(uid: "A", token: token)
    await view.finish()
    view.retained([], "missing token")
}
auth.currentUser = User(uid: "A", duringToken: { auth.currentUser = b })
await view.finish()
view.retained([], "account changed while obtaining the token")

auth.currentUser = a
for (code, payload) in [(0, deleted), (199, deleted), (202, deleted), (204, ""), (299, deleted),
                        (300, deleted), (401, deleted), (503, deleted), (200, ""), (200, "<html>"),
                        (200, "{}"), (200, #"{"status":"pending"}"#)] {
    events = []
    http.status = code
    http.body = payload
    let session = view.appState.consentSession
    let invalidations = view.appState.invalidations
    await view.finish()
    view.retained(["request"], "unconfirmed deletion: \(code), \(payload)")
    check(view.appState.canUseApp && view.appState.reminders && !view.appState.isDeletingAccount &&
          !EventTracker.shared.deletionPending &&
          view.appState.invalidations == invalidations + 1 && view.appState.consentSession != session,
          "failed deletion restores reminders without reviving stale requests")
}
http.body = deleted
http.redirect = true
events = []
await view.finish()
view.retained(["request"], "redirect")
http.redirect = false
for replacement in [nil, b] as [User?] {
    events = []
    auth.currentUser = a
    http.duringRequest = { auth.currentUser = replacement }
    await view.finish()
    view.retained(["request"], "stale response must not sign out or reset the new user")
}

events = []
auth.currentUser = a
http.duringRequest = {
    http.duringRequest = nil
    check(view.appState.isDeletingAccount && !view.appState.canUseApp && !view.appState.reminders &&
          view.appState.consentSession == nil && EventTracker.shared.deletionPending,
          "suspend data access, tracking and notifications throughout deletion")
    let second = SettingsView(view.appState)
    await second.finish()
    second.retained(["request"], "second confirmation while deletion is in flight")
}
await view.finish()
check(view.deleteErrorMessage == nil && view.appState.needsOnboarding && !view.appState.isDeletingAccount &&
      auth.currentUser == nil && view.appState.consentSession == nil && !view.appState.reminders &&
      events == ["request", "signOut", "reset"], "confirmed deletion resets once and waits for fresh consent before sign-in")

let retry = SettingsView(AppState())
events = []
auth.currentUser = a
auth.signOutFails = true
await retry.finish()
retry.retained(["request", "signOut"], "sign-out failure")
check(!retry.appState.isDeletingAccount && !retry.appState.canUseApp && !retry.appState.reminders &&
      retry.appState.consentSession == nil && EventTracker.shared.deletionPending,
      "remote deletion confirmed: allow retry but never resume syncing a deleted UID")
auth.signOutFails = false
auth.currentUser = b
await retry.finish()
retry.retained(["request", "signOut"], "retry must not sign out a different user")
auth.currentUser = User(uid: "A", token: nil)
await retry.finish()
check(retry.deleteErrorMessage == nil && retry.appState.needsOnboarding && !retry.appState.isDeletingAccount &&
      auth.currentUser == nil && retry.appState.consentSession == nil && !retry.appState.reminders &&
      !EventTracker.shared.deletionPending &&
      events == ["request", "signOut", "signOut", "reset"], "retry sign-out for the confirmed UID without another DELETE or sign-in")
print("\(checks) account deletion checks passed")
