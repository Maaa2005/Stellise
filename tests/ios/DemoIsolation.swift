// Run with run_demo_isolation.py. These are test doubles, not app-target code.
import Combine
import Foundation
import Synchronization

private let calls = Mutex(Set<String>())
private func record(_ event: String) { calls.withLock { _ = $0.insert(event) } }
func debugLog(_ args: Any...) {}

protocol UIApplicationDelegate {}
struct UIApplication { typealias LaunchOptionsKey = String }
enum FirebaseApp { static func configure() { record("configure") } }
struct User {
    let uid = "fixture"
    func getIDToken() async throws -> String { record("token"); return "fixture" }
}
struct AuthResult { let user = User() }
typealias AuthStateDidChangeListenerHandle = Int
final class Auth {
    static let fixture = Auth()
    static func auth() -> Auth { record("auth"); return fixture }
    var currentUser: User?
    func signInAnonymously(_ completion: (AuthResult?, Error?) -> Void) {
        record("signIn"); currentUser = User(); completion(AuthResult(), nil)
    }
    func signInAnonymously() async throws -> AuthResult {
        record("recreate"); currentUser = User(); return AuthResult()
    }
    func signOut() throws { record("signOut"); currentUser = nil }
    func addStateDidChangeListener(_ action: (Auth, User?) -> Void) -> Int { record("listener"); return 1 }
    func removeStateDidChangeListener(_ id: Int) { record("removeListener") }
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
    typealias Stream = AsyncStream<VerificationResult<Transaction>>
    static var updates: Stream { record("transactions"); return Stream { $0.finish() } }
    static var currentEntitlements: Stream { record("entitlements"); return Stream { $0.finish() } }
    func finish() async { record("finish") }
}
struct Product {
    enum Result { case success(VerificationResult<Transaction>), pending, userCancelled }
    static func products(for ids: [String]) async throws -> [Product] { record("products"); return [Product()] }
    func purchase() async throws -> Result { record("purchase"); return .userCancelled }
}
enum AppStore { static func sync() async throws { record("restore") } }
struct URLSession {
    static let shared = Self()
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        record(url.lastPathComponent)
        let body = url.lastPathComponent == "delete_account" ? #"{"status":"deleted"}"#
            : #"{"premium":false,"trial_active":false,"trial_ends_at":"2020-01-01T00:00:00Z"}"#
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
struct UserDefaults {
    static var standard: Self { record("defaults"); return Self() }
    func set(_ value: Any?, forKey key: String) { record("set:" + key) }
    func string(forKey key: String) -> String? { nil }
    func data(forKey key: String) -> Data? { nil }
    func bool(forKey key: String) -> Bool { false }
}
// Never hand Foundation a file URL, even for the pre-fix code or the ordinary-launch control.
struct FileManager {
    static var `default`: Self { record("files"); return Self() }
    func containerURL(forSecurityApplicationGroupIdentifier id: String) -> URL? { nil }
    func urls(for dir: Foundation.FileManager.SearchPathDirectory,
              in mask: Foundation.FileManager.SearchPathDomainMask) -> [URL] { [] }
    func removeItem(at url: URL) throws { record("removeFile") }
}
struct AlarmManager {
    static let shared = Self()
    func stop(id: UUID) throws { record("stop") }
    func cancel(id: UUID) throws { record("cancel") }
}
struct UNUserNotificationCenter {
    static func current() -> Self { Self() }
    func removePendingNotificationRequests(withIdentifiers ids: [String]) { record("removeNotification") }
}
struct WidgetCenter {
    static let shared = Self()
    func reloadAllTimelines() { record("widgets") }
}

enum CLAuthorizationStatus: Int { case notDetermined, authorizedWhenInUse, authorizedAlways, denied, restricted }
struct CLLocationCoordinate2D { var latitude = 0.0; var longitude = 0.0 }
struct CLLocation { let coordinate = CLLocationCoordinate2D() }
protocol CLLocationManagerDelegate: AnyObject {}
let kCLLocationAccuracyReduced = 0
final class CLLocationManager {
    init() { record("location") }
    var authorizationStatus = CLAuthorizationStatus.authorizedWhenInUse
    weak var delegate: CLLocationManagerDelegate?
    var desiredAccuracy = 0
    func requestWhenInUseAuthorization() { record("locationPermission") }
    func requestLocation() { record("requestLocation") }
}
struct CLError: Error {
    enum Code { case locationUnknown, denied }
    init(_ code: Code) {}
}
struct EKEvent {}
struct EKEventStore {
    init() { record("calendar") }
    enum Kind { case event }
    enum Status { case fullAccess, writeOnly }
    static func authorizationStatus(for kind: Kind) -> Status { record("calendarStatus"); return .fullAccess }
    func requestFullAccessToEvents(_ reply: (Bool, Error?) -> Void) { record("calendarPermission"); reply(true, nil) }
    func calendars(for kind: Kind) -> [Int] { [] }
    func predicateForEvents(withStart: Date, end: Date, calendars: [Int]) -> Int { 0 }
    func events(matching: Int) -> [EKEvent] { record("events"); return [] }
}
enum MapKitHelper {
    static func calculateTravelTime(from: CLLocationCoordinate2D, to: String, mode: String) async -> Int? {
        record("map"); return nil
    }
}
protocol AlarmMetadata {}
enum Color { case blue, purple, red, gray }
struct AVAudioPlayer {}
typealias IntentDialog = String
struct SoundAnalyzer {
    func stopAnalyzing(saveStats: Bool = true) { record(saveStats ? "saveStats" : "stopAnalyzer") }
}
struct SleepSoundManager {
    enum SleepSound: String { case bonfire }
    var selectedSound = SleepSound.bonfire
}
struct SensorManager {
    var isDetecting = false
    func startDetection(threshold: Double) { record("sensor") }
    func stopDetection() { record("stopSensor") }
}
extension AppState {
    func setupSensorLink() { record("sensorLink") }
    func flushPendingNightSave() { record("flush") }
    func cancelPendingNightSave() { record("cancelNightSave") }
}
extension SubscriptionManager {
    // The fake update stream finishes immediately. Wait for the detached listener
    // so a real subscription cannot slip past a fast negative assertion.
    func drainUpdates() async { await updateListenerTask?.value }
}
@MainActor final class Host {
    enum Phase { case active, background }
    let appState = AppState()
    let subscriptionManager = SubscriptionManager()
    var currentHour = 0
    var deletionUID: String?
    var deleteErrorMessage: String?
    func checkTimeAndSwitchTab() {}
    func handlePendingAlarmKitAlarm() { record("pendingAlarm") }
}

@MainActor func checkLaunch() async {
    let expected = CommandLine.arguments[1]
    let signedIn = CommandLine.arguments.contains("-existing")
    if signedIn { Auth.fixture.currentUser = User() }
    let launched = AppDelegate().application(UIApplication())
    // Simulate an existing account even when startup authentication was suppressed.
    Auth.fixture.currentUser = User()
    let host = Host()
    let state = host.appState, store = host.subscriptionManager
    await store.drainUpdates()
    let boot = calls.withLock { $0 }
    state.locationManager.lastKnownLocation = CLLocationCoordinate2D()
    host.transition(to: .active)
    host.transition(to: .background)
    host.transition(to: .active)
    await store.loadProducts()
    await store.purchase(Product())
    await store.restore()
    await store.updateStatus()
    let request = await StelliseAPI.authorizedRequest(path: "/fixture", for: "fixture")
    let byURL = await StelliseAPI.authorizedRequest(url: URL(string: StelliseAPI.baseURL + "/fixture")!)
    let user = await StelliseAPI.waitForSignedInUser(timeout: 0)
    await state.fetchWeatherForCurrentLocation()
    for mode in ["driving", "transit"] {
        _ = await state.fetchTravelTime(origin: "A", destination: "B", mode: mode, isPremium: true)
    }
    _ = await state.calendarManager.requestAccess()
    _ = await state.calendarManager.fetchTodayAndTomorrowEvents()
    _ = SoundGateMode.current
    _ = SoundGateStats.loadLastNight()
    SoundGateStats().saveAsLastNight()
    state.save()
    state.reloadSharedUserData()
    _ = AppState.loadUserData(appGroupID: "fictional")
    _ = SharedDataLoader.loadUserData()
    _ = SharedDataLoader.completeNextTask()
    state.userData.masterTasks = ["fixture"]
    host.openDelete()
    host.pressDelete()
    var blocked = false
    if expected == "live" {
        // The confirmed deletion now includes sign-out, reset and creating the next account.
        for _ in 0..<1000 {
            if calls.withLock({ $0.contains("recreate") }) || host.deleteErrorMessage != nil { break }
            await Task.yield()
        }
    } else {
        // Even callers that bypass both UI guards must not touch Firebase or storage.
        do { try await state.deleteAccount(for: "fixture") } catch is CancellationError { blocked = true }
        catch { print("Unexpected error deleting fixture"); exit(1) }
        state.resetAllUserData()
    }
    await Task.yield()
    let premium = store.isPremium, trialEndsAt = store.trialEndsAt
    let seen = calls.withLock { $0 }
    var ok = launched
    if expected == "live" {
        ok = ok && boot.contains("signIn") == !signedIn
        ok = ok && boot.isSuperset(of: ["configure", "listener", "transactions", "location", "files", "calendar"])
        ok = ok && seen.isSuperset(of: ["sync_entitlement", "set:trialEndOfferShown", "entitlements", "products",
            "purchase", "restore", "pendingAlarm", "get_weather", "get_travel_time", "map", "events", "delete_account",
            "signOut", "cancelNightSave", "stopAnalyzer", "cancel", "removeNotification", "recreate"])
        ok = ok && host.deletionUID == "fixture" && host.deleteErrorMessage == nil && state.needsOnboarding
        ok = ok && request != nil && byURL != nil && user != nil && !blocked && store.showTrialEndedOffer
    } else {
        #if DEBUG
        ok = ok && DemoScene.current?.rawValue == expected
        #endif
        ok = ok && seen.isEmpty && request == nil && byURL == nil && user == nil && blocked && !state.needsOnboarding
        ok = ok && !premium && !store.showTrialEndedOffer && trialEndsAt == nil && store.products.isEmpty
        ok = ok && host.deletionUID == nil && state.userData.dailyTasks.isEmpty && state.userData.lastScheduleDate.isEmpty
        ok = ok && state.userData.masterTasks == ["fixture"] && state.userData.sleepReports.count == 7
        ok = ok && state.selectedTab == (expected == "night" ? 1 : 0) && host.deleteErrorMessage == nil
    }
    guard ok else { print("FAIL \(expected): boot=\(boot.sorted()), calls=\(seen.sorted())"); exit(1) }
}
