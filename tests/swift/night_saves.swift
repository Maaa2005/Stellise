// Run via night_saves.py, which inserts the AppState methods under test.
import Foundation
import Combine

nonisolated enum AppMode { static let isDemo = false }
final class AppState {
    // APP STATE METHODS
    init() { userData = UserData() }
    let appGroupID = "fixture", bedtimeReminderID = "fixture", snoozeGuardAlarmID = UUID()
    var snoozeGuardTask: Task<Void, Never>?
    var needsOnboarding = false, isSmartAlarmWindow = false, smartAlarmTriggered = false, isAlarmRinging = false
    var pendingSleepReportModal = false, selectedTab = 1, movementThreshold = 1.9
    var sleepSessionStart: Date?, lastAIGenerationDate: Date?
    var nightlyMovementCount = 0, nightlySnoreCount = 0, lastSleepScore = 0
    var lastSleepSummary: String?, lastSleepAdvice: String?
    let sensorManager = Detector(), soundAnalyzer = Detector(), calendarManager = Detector(), locationManager = Detector()
    func startAlarmEffects() { check(false, "unexpected alarm") }
    func cancelMorningAlarm() {}
    var pending: Task<Void, Never>? { nightSaveTask }
    func finalize() { finalizeSleepReport() }
}

func debugLog(_ message: String) {}
func withAnimation(_ body: () -> Void) { body() }
var failures = 0
func check(_ ok: Bool, _ name: String) {
    if !ok { print("FAIL:", name); failures += 1 }
}
enum Phase { case active }
typealias IntentDialog = String
struct IntentResult {
    static func result(dialog: String) -> IntentResult { IntentResult() }
}
struct AlarmManager {
    static let shared = AlarmManager()
    func stop(id: UUID) throws {}
    func cancel(id: UUID) throws {}
}
struct UNUserNotificationCenter {
    static func current() -> Self { Self() }
    func removePendingNotificationRequests(withIdentifiers: [String]) {}
}
final class WidgetCenter {
    static let shared = WidgetCenter()
    var reloads = 0
    func reloadAllTimelines() { reloads += 1 }
}
final class Detector {
    var running = true, storedStats = false
    func stopDetection() { running = false }
    func stopAnalyzing(saveStats: Bool = true) { running = false; storedStats = saveStats }
    func requestAccess() async -> Bool { false }
    func requestLocation() async throws {}
}
struct Delay {
    static func sleep(for duration: Duration) async throws {
        check(duration == .seconds(45), "batch interval")
        try Task.checkCancellation()
        await Task.yield()
    }
}
final class Disk {
    static let shared = Disk()
    var bytes: Data?
    var writes = 0
    var data: UserData? {
        get { bytes.flatMap { try? JSONDecoder().decode(UserData.self, from: $0) } }
        set { bytes = newValue.map { try! JSONEncoder().encode($0) } }
    }
    func containerURL(forSecurityApplicationGroupIdentifier: String) -> URL? { URL(fileURLWithPath: "/fixture") }
    enum Directory { case documentDirectory, userDomainMask }
    func urls(for: Directory, in: Directory) -> [URL] { [] }
    func read(_ url: URL) throws -> Data {
        guard let bytes else { throw CocoaError(.fileReadNoSuchFile) }
        return bytes
    }
    func write(_ data: Data, _ url: URL) throws { bytes = data; writes += 1 }
    func removeItem(at url: URL) throws { bytes = nil }
}
struct Coordinator {
    struct WritingOptions: OptionSet {
        let rawValue: Int
        static let forDeleting = Self(rawValue: 1)
    }
    static var beforeAccess: (() -> Void)?
    func coordinate(writingItemAt url: URL, options: WritingOptions, error: inout NSError?, byAccessor: (URL) -> Void) {
        let action = Self.beforeAccess
        Self.beforeAccess = nil
        action?()
        byAccessor(url)
    }
}

func run() async throws {
    let disk = Disk.shared
    let app = AppState()
    app.dailyTasks = ["A", "B"].map { MyTask(title: $0, time: "07:00", duration: "5 min", source: "routine") }
    app.startNightSession()
    let widgets = WidgetCenter.shared.reloads
    app.handleMovement(2); app.handleSoundDetection("Snoring"); app.handleSoundDetection("Snoring")
    let pending = app.pending!
    check(disk.data?.nightlySnoreCount == 0, "no write per detection")
    _ = try await CompleteTaskIntent().perform()
    disk.data?.alarmMinute = 17
    let before = disk.writes
    app.activate()
    check(app.dailyTasks.first?.isCompleted == true && app.dailyTasks.last?.isCompleted == false, "Siri before foreground")
    check(app.userData.alarmMinute == 17, "non-night fields survive")
    check(disk.data?.nightlySnoreCount == 2 && disk.data?.nightlyMovementCount == 1, "both counters")
    app.flushPendingNightSave(); app.activate(); await pending.value
    check(disk.writes == before + 1 && WidgetCenter.shared.reloads == widgets, "one write, no write-back on reload")

    app.handleMovement(2)
    let delayed = app.pending!
    Coordinator.beforeAccess = { disk.data?.dailyTasks[1].isCompleted = true }
    await delayed.value
    check(disk.data?.dailyTasks.allSatisfy(\.isCompleted) == true && disk.data?.nightlyMovementCount == 2, "edit right before timer")
    app.userData.alarmMinute = 18; app.save()
    check(disk.data?.dailyTasks.last?.isCompleted == true && disk.data?.alarmMinute == 18, "ordinary save after batch")
    app.handleMovement(2); app.finalize()
    check(app.pending == nil && disk.data?.sleepSessionStart == nil && disk.data?.dailyTasks.last?.isCompleted == true, "finalize")
    app.startNightSession()
    app.handleMovement(2); app.flushPendingNightSave()
    disk.data?.dailyTasks[1].isCompleted = false
    _ = try await CompleteTaskIntent().perform()
    check(disk.data?.nightlyMovementCount == 1 && disk.data?.dailyTasks.last?.isCompleted == true, "Siri after flush")

    let saved = disk.data!
    for stale in [nil, Data([0]), try JSONEncoder().encode(UserData())] as [Data?] {
        disk.bytes = stale
        app.handleMovement(2); app.flushPendingNightSave()
        check(disk.bytes == stale, "no write to missing, unreadable or different session")
    }
    disk.bytes = Data([0]); app.save()
    check(disk.bytes == Data([0]), "ordinary save does not overwrite an unreadable file")
    disk.data = saved
    app.handleSoundDetection("Snoring")
    let oldTask = app.pending!
    app.isSmartAlarmWindow = true
    app.resetAllUserData()
    check(app.pending == nil && oldTask.isCancelled && app.sleepSessionStart == nil, "reset cancels pending session")
    check(!app.sensorManager.running && !app.soundAnalyzer.running && !app.soundAnalyzer.storedStats, "detectors stopped")
    app.handleMovement(3); app.handleSoundDetection("Snoring"); app.handleSoundDetection("Cough")
    app.flushPendingNightSave(); app.startNightSession(); app.save(); app.activate()
    _ = try await CompleteTaskIntent().perform()
    await oldTask.value
    check(disk.bytes == nil && app.pending == nil && app.needsOnboarding, "no recreation after reset")
    await app.finishOnboarding(didLinkCalendar: false)
    check(disk.data?.dailyTasks.isEmpty == true && !app.needsOnboarding, "new setup can save")
    app.startNightSession(); app.handleMovement(3); app.flushPendingNightSave()
    check(disk.data?.nightlyMovementCount == 1 && disk.data?.nightlySnoreCount == 0, "no previous counts")
    if failures != 0 { exit(1) }
    print("OK: Siri and night writes in both orders, coalescing, reload, finalize, reset and new setup")
}
try await run()
