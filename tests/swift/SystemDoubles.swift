// Test-only replacements for Apple services. No EventKit, AlarmKit, network, sound or user defaults.
import Foundation
import Combine

func debugLog(_ message: String) {}
func withAnimation(_ action: () -> Void) { action() }
enum Color { case blue, purple, red, gray, orange }
enum Phase { case active }
struct Product { let price: Decimal; let priceFormatStyle: Decimal.FormatStyle.Currency }
enum Disk {
    static var data: Data?
    static func read(_ url: URL) -> Data? { data }
    static func write(_ bytes: Data, _ url: URL) throws { data = bytes }
    static func clear(_ url: URL) { data = nil }
}
final class UserDefaults {
    static let standard = UserDefaults()
    var values: [String: Any] = [:]
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func removeObject(forKey key: String) { values[key] = nil }
}
struct WidgetCenter { static let shared = WidgetCenter(); func reloadAllTimelines() {} }
struct MorningChallenge { static let shared = MorningChallenge(); func reset() {} }
final class SubscriptionManager { var isPremium = false; func updateStatus() async {} }
final class EventTracker {
    enum Name { case appOpen, tasksAI, tasksFallback, onboardingDone, nightStarted }
    static let shared = EventTracker()
    var deletionPending = false
    var events: [Name] = []
    var flushes = 0
    func track(_ name: Name) { events.append(name) }
    func trackOncePerDay(_ name: Name) { track(name) }
    func flush() async { flushes += 1 }
    func reset() { events = []; flushes = 0 }
}
final class SleepSoundManager {
    enum SleepSound: String { case none }
    var selectedSound = SleepSound.none
    func prepareForAlarm() {}
}
final class SensorManager {
    var isDetecting = false
    func startDetection(threshold: Double) {}
    func stopDetection() {}
}
final class SoundAnalyzer { func stopAnalyzing() {} }
final class AVAudioPlayer {
    static var playing = false
    func play() { Self.playing = true }
    func stop() { Self.playing = false }
}
nonisolated func AudioServicesPlaySystemSound(_ id: Int) {}
nonisolated let kSystemSoundID_Vibrate = 0
struct Point { var latitude = 0.0, longitude = 0.0 }
final class LocationManager {
    var lastKnownLocation: Point?
    func requestLocation() async throws -> Point? { nil }
}
enum MapKitHelper {
    static func calculateTravelTime(from: Point, to: String, mode: String,
                                    canUseDestination: () -> Bool = { true }) async -> Int? { 600 }
}
struct EKEvent {
    var title: String? = "fixture-event", location: String?
    var startDate = Date().addingTimeInterval(7200), endDate = Date().addingTimeInterval(8400)
    var isAllDay = false
}
final class EKEventStore {
    enum Entity { case event }
    enum Access { case fullAccess, denied, writeOnly }
    static var permission = Access.fullAccess
    static var reads = 0
    static var location: String?
    static func authorizationStatus(for: Entity) -> Access { permission }
    func requestFullAccessToEvents(_ done: (Bool, Error?) -> Void) { done(Self.permission == .fullAccess, nil) }
    func calendars(for: Entity) -> [Int] { [] }
    func predicateForEvents(withStart: Date, end: Date, calendars: [Int]?) -> Date { withStart }
    func events(matching date: Date) -> [EKEvent] {
        Self.reads += 1
        return [EKEvent(location: Self.location, startDate: date.addingTimeInterval(23 * 3600))]
    }
}
struct UIApplication { enum LaunchOptionsKey: Hashable {} }
struct FirebaseApp { static func configure() {} }
struct Auth {
    static var onToken: (() -> Void)?
    static var loggedIn = true
    static var signIns = 0
    static func auth() -> Auth { Auth() }
    var uid: String { "fixture" }
    var user: Auth { self }
    var currentUser: Auth? { Self.loggedIn ? self : nil }
    func signInAnonymously(_ completion: (Auth?, Error?) -> Void) { Self.signIns += 1 }
    func signOut() throws { Self.loggedIn = false }
    func getIDToken() async throws -> String { Auth.onToken?(); return "fake" }
}
enum StelliseAPI {
    static let baseURL = "https://example.invalid"
    // 退会操作そのものは account-deletion.sh で本物の認証処理を通す。
    static func authorizedRequest(path: String, method: String, for uid: String) async -> URLRequest? {
        fatalError("Unexpected account request in calendar or alarm flow")
    }
}
final class URLSession {
    static let shared = URLSession()
    static var sent: [URLRequest] = []
    static var beforeResponse: (() -> Void)?
    init(configuration: URLSessionConfiguration? = nil) {}
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        Self.sent.append(request)
        Self.beforeResponse?()
        let route = request.url!.path.hasSuffix("get_travel_time")
        let json = route ? #"{"duration_seconds":900,"has_delay":false,"summary":"fixture-route"}"#
                         : #"[{"title":"fixture-task","duration":"5 min","time":"08:00","source":"ai"}]"#
        return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
struct UNCalendarNotificationTrigger { let dateMatching: DateComponents; let repeats: Bool }
final class UNMutableNotificationContent {
    enum Sound { case `default` }
    var title = "", body = ""
    var sound = Sound.default
}
struct UNNotificationRequest { let identifier: String; let content: UNMutableNotificationContent; let trigger: UNCalendarNotificationTrigger }
final class UNUserNotificationCenter {
    enum Option { case alert, sound, badge }
    private static let instance = UNUserNotificationCenter()
    static func current() -> UNUserNotificationCenter { instance }
    var requests: [String: String] = [:]
    var prompts = 0
    var beforeAuthorization: (() -> Void)?
    var beforeAdd: (() -> Void)?
    func requestAuthorization(options: [Option]) async throws -> Bool {
        prompts += 1; beforeAuthorization?(); return true
    }
    func requestAuthorization(options: [Option], completion: (Bool, Error?) -> Void) {
        prompts += 1; beforeAuthorization?(); completion(true, nil)
    }
    func add(_ request: UNNotificationRequest, completion: (Error?) -> Void) {
        beforeAdd?(); requests[request.identifier] = request.content.body; completion(nil)
    }
    func add(_ request: UNNotificationRequest) async throws { add(request) { _ in } }
    func removePendingNotificationRequests(withIdentifiers ids: [String]) { for id in ids { requests[id] = nil } }
    func removeDeliveredNotifications(withIdentifiers: [String]) {}
}
protocol AlarmMetadata {}
struct StopMorningAlarmIntent {}
struct AlarmPresentation { struct Alert { let title: String }; let alert: Alert }
struct AlarmAttributes<M> { let presentation: AlarmPresentation; let tintColor: Color }
final class AlarmManager {
    struct Relative {
        enum Weekday { case sunday, monday, tuesday, wednesday, thursday, friday, saturday }
        struct Time { let hour: Int; let minute: Int }
        enum Repeats { case weekly([Weekday]) }
        let time: Time; let repeats: Repeats
    }
    enum Schedule { case fixed(Date), relative(Relative) }
    enum AlarmConfiguration<M> { case alarm(schedule: Schedule, attributes: AlarmAttributes<M>, stopIntent: StopMorningAlarmIntent? = nil) }
    enum State { case alerting, authorized }
    struct Ring { let id: UUID; var state = State.alerting }
    static let shared = AlarmManager()
    var alarms: [Ring] { get throws { ringing.map { Ring(id: $0) } } }
    var ringing = Set<UUID>(), booked = Set<UUID>(), rejected = Set<UUID>()
    var beforeSchedule: (() -> Void)?
    var authorizationState = State.authorized
    func requestAuthorization() async throws -> State { .authorized }
    func schedule<M>(id: UUID, configuration: AlarmConfiguration<M>) async throws {
        beforeSchedule?()
        if rejected.contains(id) { throw URLError(.unknown) }
        booked.insert(id)
    }
    func stop(id: UUID) throws { ringing.remove(id) }
    func cancel(id: UUID) throws { booked.remove(id) }
}
