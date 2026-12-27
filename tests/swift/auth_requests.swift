// Run via auth_requests.py. Only service boundaries and unrelated AppState fields are doubles.
import Foundation

nonisolated enum AppMode { static let isDemo = false }
var failures = 0
func check(_ ok: Bool, _ message: String) {
    if !ok { print("FAIL:", message); failures += 1 }
}
func debugLog(_ message: String) {}
func cancel() { withUnsafeCurrentTask { $0?.cancel() } }

enum Scenario: CaseIterable {
    case delayed, immediate, lastPoll, deadline, offline, tokenError, empty, blank, switched, cancelled, cancelWait, cancelToken
    var succeeds: Bool { self == .immediate || self == .delayed || self == .lastPoll }
}
final class Auth {
    static let shared = Auth()
    static func auth() -> Auth { shared }
    var scenario = Scenario.immediate
    var now = Duration.zero
    var newUser = false
    var currentUser: User? {
        switch scenario {
        case .delayed, .cancelWait: if now < .milliseconds(400) { return nil }
        case .lastPoll: if now < .milliseconds(9800) { return nil }
        case .deadline: if now < .seconds(10) { return nil }
        case .offline: return nil
        default: break
        }
        return User(uid: newUser ? "other" : "fixture")
    }
}
struct User {
    let uid: String
    func getIDToken() async throws -> String {
        switch Auth.shared.scenario {
        case .tokenError: throw URLError(.notConnectedToInternet)
        case .empty: return ""
        case .blank: return " \n"
        case .switched: Auth.shared.newUser = true
        case .cancelToken: cancel()
        default: break
        }
        return "fixture"
    }
}
struct ContinuousClock {
    var now: Duration { Auth.shared.now }
    func sleep(until deadline: Duration) async throws {
        check(deadline > now && deadline <= .seconds(10), "bounded wait")
        Auth.shared.now = deadline
        if Auth.shared.scenario == .cancelWait { cancel(); throw CancellationError() }
    }
}
final class RequestSpy {
    static let shared = RequestSpy()
    var requests: [URLRequest] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let url = request.url!
        let body: String
        switch url.lastPathComponent {
        case "get_weather": body = #"{"main":{"temp":5,"feels_like":4},"weather":[],"coord":{"lat":0,"lon":0},"sys":{"sunrise":0,"sunset":0}}"#
        case "get_travel_time": body = #"{"duration_seconds":60,"has_delay":false,"summary":"ok"}"#
        case "suggest_tasks": body = #"[{"title":"ok","source":"ai"}]"#
        default: body = "{}"
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
struct EKEvent { var title: String?; var startDate, endDate: Date }
struct MyTask: Decodable { var title, source: String }
struct Config { var masterTasks = ["A"]; var feedbackHistory: [TaskFeedback] = [] }
struct Point { var latitude = 0.0, longitude = 0.0 }
struct Location { var lastKnownLocation: Point? = Point() }
enum MapKitHelper {
    static func calculateTravelTime(from: Point, to: String, mode: String) async -> Int? { 90 }
}
final class AppState {
    let serverBaseURL = StelliseAPI.baseURL
    let locationManager = Location(), userData = Config()
    var rawWeatherResponse: WeatherResponse?
    var estimatedTravelTime = "", routeSummary = "", currentTempFeelsLike = "", backgroundImageName = "", weatherIconName = ""
    var isTrafficDelayDetected = false, isWeatherIconSystem = false
    var taskPlanNotice: String?
    var dailyTasks: [MyTask] = []
    let lastSleepScore = 0
    static let hhmmFormatter = DateFormatter(), aiDateTimeFormatter = DateFormatter(), aiUnavailableNotice = "offline"
    var fallback = false
    func generateFallbackTasks(departureTime: Date, notice: String? = nil) { fallback = true }

    // The request probe starts after StoreKit has captured the account and sync revision.
    private func isCurrent(_ started: UInt64) -> Bool {
        !Task.isCancelled && started == 1 && Auth.auth().currentUser?.uid == "fixture"
    }

    func exercise(_ endpoint: String, _ scenario: Scenario) async {
        let auth = Auth.shared, spy = RequestSpy.shared
        auth.now = .zero; auth.newUser = false; auth.scenario = scenario
        spy.requests = []
        let label = "\(endpoint) \(scenario)"
        if scenario == .cancelled { cancel() }
        switch endpoint {
        case "get_weather":
            await fetchWeatherForCurrentLocation()
            check((rawWeatherResponse != nil) == scenario.succeeds, label)
        case "get_travel_time":
            let time = await fetchTravelTime(origin: "A", destination: "B+C&D", mode: "driving", isPremium: true)
            check(time == (scenario.succeeds ? 60 : 1800), label)
        case "suggest_tasks":
            await updateTasksViaAI(departureTime: Date(timeIntervalSince1970: 0), events: [], isPremium: false, isBasedOnEvent: false)
            check(fallback == (!scenario.succeeds && !Task.isCancelled), label + " fallback")
            check((dailyTasks.first?.title == "ok") == scenario.succeeds, label + " response")
        default:
            await syncWithServer(signedTransactions: ["example"], uid: "fixture", started: 1)
        }
        check(spy.requests.count == (scenario.succeeds ? 1 : 0), label + " dispatch count")
        if scenario == .cancelWait { check(auth.now == .milliseconds(200), label + " stopped polling") }
        guard let request = spy.requests.first else { return }
        check(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture", label + " missing authorization")
        check(request.url?.lastPathComponent == endpoint, label + " URL")
        if endpoint == "get_travel_time" { check(request.url!.absoluteString.contains("B%2BC%26D"), "query escaping") }
        if endpoint == "sync_entitlement" || endpoint == "suggest_tasks" {
            check(request.httpMethod == "POST" && request.httpBody != nil, label + " JSON body")
        } else { check(request.httpMethod == "GET", label + " read method") }
    }
}
for endpoint in ["get_weather", "get_travel_time", "suggest_tasks", "sync_entitlement"] {
    for scenario in Scenario.allCases {
        await Task { @MainActor in await AppState().exercise(endpoint, scenario) }.value
    }
}
Auth.shared.scenario = .offline
RequestSpy.shared.requests = []
let transit = await AppState().fetchTravelTime(origin: "A", destination: "B", mode: "transit", isPremium: true)
check(transit == 90 && RequestSpy.shared.requests.isEmpty, "local transit")
if failures != 0 { exit(1) }
print("OK: 4 endpoints × \(Scenario.allCases.count) auth states + local transit")
