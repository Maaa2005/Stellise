import SwiftUI
import Foundation
import Combine
import EventKit
import AVFoundation
import AudioToolbox
import CoreLocation
import FirebaseAuth
import MapKit
@preconcurrency import UserNotifications
import AlarmKit
import WidgetKit


struct TaskFeedback: Codable, Hashable {
    let taskTitle: String
    let isGood: Bool
    let date: Date
}


// ==========================================
// MARK: - API通信用データ構造体
// ==========================================

struct TaskSuggestionRequest: Encodable {
    let weather_info: WeatherInfoForAI?
    let sleep_score: Int
    let calendar_events: [CalendarEventForAI]
    let user_master_tasks: [MasterTaskForAI]
    let departure_time: String
    let is_premium: Bool
    let feedback_history: [TaskFeedbackForAI]?
}
struct TaskFeedbackForAI: Encodable {
    let title: String
    let is_good: Bool
}
struct WeatherInfoForAI: Encodable {
    struct Main: Encodable { let temp: Double }
    struct Weather: Encodable { let description: String }
    let main: Main
    let weather: [Weather]
}

struct CalendarEventForAI: Encodable {
    let title: String
    let start: String
    let end: String
}

struct MasterTaskForAI: Encodable {
    let title: String
}

// 天気レスポンス定義


// AlarmKit でのアラームに付加するカスタムメタデータ（不要だが型引数として必要）
struct StelliSeAlarmMetadata: AlarmMetadata {}

// ==========================================
// MARK: - AppState (アプリの脳・統合版)
// ==========================================

@MainActor
class AppState: ObservableObject {
    
    private var snoozeGuardTask: Task<Void, Never>?
    private var isSnoozeRinging = false
    private var scheduleTask: Task<Void, Never>?
    private var trafficTask: Task<Void, Never>?
    private var reminderTask: Task<Void, Never>?
    private var morningAlarmTask: Task<Void, Never>?
    private var revision = UUID()
    private var accountID = UUID()

    private var deletionPending: Bool { isDeletingAccount || pendingSignOutUID != nil }
    var hasConsent: Bool { userData.hasConsented && !deletionPending }
    var consentSession: UUID? { hasConsent ? accountID : nil }
    var canUseApp: Bool { hasConsent && !needsOnboarding }
    private var canUseCalendar: Bool { canUseApp && userData.calendarLinked && calendarManager.hasFullAccess }

    // 再連携後でも、取り消し前の予定・経路・AI 応答には戻らない。
    private func isCurrent(_ id: UUID) -> Bool {
        !Task.isCancelled && revision == id && canUseApp && (!userData.calendarLinked || calendarManager.hasFullAccess)
    }

    private func invalidateSchedule() {
        revision = UUID()
        scheduleTask?.cancel()
        scheduleTask = nil
        isLoading = false
        stopMorningTrafficMonitoring()
        reminderTask?.cancel()
    }
    @Published var isAlarmFinished: Bool = false // ★追加: アラーム完了フラグ
    // 設定
    @Published var sleepSoundManager = SleepSoundManager()
    private let serverBaseURL = StelliseAPI.baseURL
    private let appGroupID = "group.com.stellise"
    
    // MARK: - データモデル
    @Published var userData: UserData {
        didSet {
            if oldValue.calendarLinked != userData.calendarLinked || oldValue.hasConsented != userData.hasConsented {
                invalidateSchedule()
            }
        }
    }
    /// 今日のタスク一覧。変更のたびに userData 経由で永続化し、同日中の再起動で消えないようにする。
    @Published var dailyTasks: [MyTask] = [] {
        didSet { persistDailyTasks() }
    }
    
    // MARK: - UI状態管理
    @Published private(set) var needsOnboarding: Bool = true
    /// 初期設定の直後に「明日の朝の段取り」を1回見せる（FirstPlanPreviewView）
    @Published var showFirstPlanPreview: Bool = false
    @Published var selectedTab: Int = 1
    @Published var needsScheduleRecalculation: Bool = false
    @Published var lastAIGenerationDate: Date? = nil
    
    // ロード・エラー状態管理
    @Published var isLoading: Bool = false
    @Published var connectionError: Bool = false
    /// AIの提案が使えず、いつものルーティンで並べた日に出す一言。成功したら nil。
    /// 以前は黙ってフォールバックしていたため、サーバー停止に誰も気づけなかった（docs/decisions A-4）
    @Published var taskPlanNotice: String? = nil
    
    // MARK: - タスク実行管理
    @Published var activeTaskID: UUID? = nil
    @Published var activeTaskRemainingSeconds: Int = 0
    private var taskTimer: Timer?
    
    // MARK: - アラーム・センサー・省電力
    @Published var isAlarmRinging: Bool = false
    @Published var isSmartAlarmWindow: Bool = false
    @Published var smartAlarmTriggered: Bool = false
    @Published var isFaceDown: Bool = false

    // MARK: - 天気・背景
    @Published var currentTempFeelsLike: String = "--°C"
    @Published var weatherIconName: String = "weather_sunny"
    @Published var backgroundImageName: String = "bg_sunny"
    private var rawWeatherResponse: WeatherResponse?
    @Published var isWeatherIconSystem: Bool = false
    
    
    // MARK: - 睡眠・交通情報
    @Published var lastSleepScore: Int = 0

    // MARK: - 睡眠レポート集計（端末内で完結）
    private(set) var sleepSessionStart: Date? = nil
    private var nightlySnoreCount: Int = 0
    private var nightlyMovementCount: Int = 0
    /// 新しいレポート確定後、朝画面で1回だけモーダルを出すためのフラグ
    @Published var pendingSleepReportModal: Bool = false
    var isBrightBackground: Bool {
            // 明るい背景となるOpenWeatherMapのアイコンコードのリスト
            // ("01d": 晴れ昼, "02d": 晴れ時々曇り昼, "03d": 曇り昼, "04d": 曇り昼, "09d": 霧昼, "10d": 雨昼, "13d": 雪昼, "50d": 霧昼)
        let brightBackgrounds = ["bg_sunny", "bg_cloudy", "bg_rainy"]
                
                // 現在の背景画像が、上のリストに含まれているかチェック
                return brightBackgrounds.contains(backgroundImageName)
            }
    @Published var lastSleepSummary: String? = nil
    @Published var lastSleepAdvice: String? = nil
    @Published var movementThreshold: Double = 1.9 {
        didSet {
            guard userData.movementThreshold != movementThreshold else { return }
            userData.movementThreshold = movementThreshold
            save(reloadWidgets: false)
            if sensorManager.isDetecting {
                sensorManager.stopDetection()
                sensorManager.startDetection(threshold: movementThreshold)
            }
        }
    }
    
    @Published var routeSummary: String = "確認中..."
    @Published var isTrafficDelayDetected: Bool = false
    @Published var estimatedTravelTime: String = "-- 分"
    @Published var isEmergencyScheduleShift: Bool = false
    @Published var emergencyMessage: String = ""
    
    // MARK: - 依存マネージャー
    private var currentLocationManager: LocationManager?
    var locationManager: LocationManager {
        if let currentLocationManager { return currentLocationManager }
        let manager = LocationManager()
        currentLocationManager = manager
        return manager
    }
    let sensorManager = SensorManager()
    private(set) var calendarManager = CalendarManager()
    let soundAnalyzer = SoundAnalyzer()
    
    // 内部変数
    // アプリ固有の固定 UUID（再起動後もキャンセルできるよう定数化）
    static let morningAlarmID = UUID(uuidString: "A3B7C2D1-E4F5-6789-ABCD-EF0123456789")!
    let bedtimeReminderID  = "bedtimeReminder"
    private var alarmEffectsTask: Task<Void, Never>?
    private var audioPlayer: AVAudioPlayer?
    private var morningTrafficTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    
    // MARK: - 初期化
    init() {
        if var loadedData = AppState.loadUserData(appGroupID: appGroupID) {
            if !loadedData.hasConsented { loadedData.clearCalendarPlan() }
            self.userData = loadedData
            self.needsOnboarding = !loadedData.hasConsented
            if let sound = SleepSoundManager.SleepSound(rawValue: loadedData.selectedSleepSound) {
                self.sleepSoundManager.selectedSound = sound
            }
            // 当日分のタスクを復元（再起動で朝のタスク・完了状態・並び順が消えないように）。
            // 復元できた日は生成済み扱いにして、起動のたびのAI自動再生成（クォータ消費）も防ぐ。
            if loadedData.hasConsented, loadedData.lastScheduleDate == AppState.dayKey(Date()), !loadedData.dailyTasks.isEmpty {
                self.dailyTasks = loadedData.dailyTasks
                self.lastAIGenerationDate = Date()
            }
        } else {
            self.userData = UserData()
            self.needsOnboarding = true
        }
        // 設定画面の公開値を永続化モデルから復元する。
        // property observer は初期化中の代入では呼ばれないため、不要な再保存は発生しない。
        self.movementThreshold = self.userData.movementThreshold
        self.sleepSessionStart = self.userData.sleepSessionStart
        self.nightlySnoreCount = self.userData.nightlySnoreCount
        self.nightlyMovementCount = self.userData.nightlyMovementCount
        if let latestReport = self.userData.sleepReports.max(by: { $0.date < $1.date }) {
            self.lastSleepScore = latestReport.score
            self.lastSleepSummary = latestReport.summary
            self.lastSleepAdvice = latestReport.advice
        }
        setupSensorLink()
        if needsOnboarding {
            // 旧版で同意前に作られた送信待ち・通知を、あとで送ったり表示したりしない。
            EventTracker.shared.reset()
            clearBedtimeReminders()
            UserDefaults.standard.removeObject(forKey: Self.lastTravelSecondsKey)
        } else if userData.calendarLinked && !calendarManager.hasFullAccess {
            unlinkCalendar()
        }
        // AudioSession はここでは触らない（起動しただけで他アプリの音楽を止めないため）。
        // アラーム鳴動時 (startAlarmEffects) と録音解析開始時 (SoundAnalyzer) に設定する。
    }

    // "HH:mm" の解析・整形用。端末の12/24時間設定に影響されないよう en_US_POSIX 固定
    static let hhmmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()
    /// AI に渡す日時。Date.description は UTC（例: 前日 23:10 +0000）になり、
    /// 朝の予定が夜の時刻として伝わってタスクが全部捨てられていた（2026-12-15 本番で確認）。端末の現地時刻で渡す
    static let aiDateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()
    // ==========================================
        // MARK: - フィードバック保存機能
        // ==========================================
        func recordFeedback(taskTitle: String, isGood: Bool) {
            guard canUseApp, dailyTasks.contains(where: { $0.title == taskTitle }) else { return }
            let newFeedback = TaskFeedback(taskTitle: taskTitle, isGood: isGood, date: Date())
            userData.feedbackHistory.append(newFeedback)
            
            // 溜まりすぎ防止: 最新100件だけ残す
            if userData.feedbackHistory.count > 100 {
                userData.feedbackHistory.removeFirst(userData.feedbackHistory.count - 100)
            }
            
            save() // デバイスに保存
            debugLog("📝 フィードバックを保存しました: \(taskTitle) = \(isGood ? "Good" : "Bad")")
        }
    func configureAudioSession() {
            let session = AVAudioSession.sharedInstance()
            do {
                // .playAndRecord: 再生と録音を両立
                // .defaultToSpeaker: 受話口ではなくスピーカーから強制的に音を出す (マナーモード回避の鍵)
                // .allowBluetooth: Bluetoothイヤホン対応
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
                try session.setActive(true)
                debugLog("🔊 AudioSession設定完了: PlayAndRecord + DefaultToSpeaker")
            } catch {
                debugLog("❌ AudioSession設定エラー: \(error)")
            }
        }
    // ==========================================
    // MARK: - スマートスケジュール更新
    // ==========================================
        
    func refreshSmartSchedule(isPremium: Bool, forceRegenerate: Bool = false) async {
        guard canUseApp, !Task.isCancelled else { return }
        if userData.calendarLinked && !calendarManager.hasFullAccess { unlinkCalendar() }
        if let scheduleTask {
            await scheduleTask.value
            return
        }
        let id = revision
        isLoading = true
        connectionError = false
        let task = Task { @MainActor in
            await buildSchedule(isPremium: isPremium, forceRegenerate: forceRegenerate, id: id)
        }
        scheduleTask = task
        await task.value
        guard revision == id else { return }
        scheduleTask = nil
        isLoading = false
    }

    private func buildSchedule(isPremium: Bool, forceRegenerate: Bool, id: UUID) async {
            guard isCurrent(id) else { return }
            await fetchWeatherForCurrentLocation()
            guard isCurrent(id) else { return }
            let events = canUseCalendar ? calendarManager.fetchTodayAndTomorrowEvents(linked: userData.calendarLinked) : []
            
            // 2. 出発時間の計算
            let now = Date()
            let upcomingEvents = events.filter { $0.startDate > now && !$0.isAllDay }.sorted { $0.startDate < $1.startDate }
            
            var routineEndDate: Date
            var isBasedOnEvent: Bool = false
            
            if let targetEvent = upcomingEvents.first {
                // パターンA: 予定がある場合
                isBasedOnEvent = true
                var travelSeconds = 1800
                
                if let location = targetEvent.location, !location.isEmpty {
                    let originStr: String
                    if let lat = locationManager.lastKnownLocation?.latitude,
                       let lon = locationManager.lastKnownLocation?.longitude {
                        originStr = "\(lat),\(lon)"
                    } else {
                        originStr = "Current Location"
                    }
                    
                    travelSeconds = await fetchTravelTime(
                        origin: originStr,
                        destination: location,
                        mode: userData.travelMode,
                        isPremium: isPremium, id: id
                    )
                    guard isCurrent(id) else { return }
                }
                routineEndDate = targetEvent.startDate.addingTimeInterval(-Double(travelSeconds))
                
            } else {
                // パターンB: 予定がない場合（ユーザーの起床時間基準）
                isBasedOnEvent = false
                var components = Calendar.current.dateComponents([.year, .month, .day], from: now)
                components.hour = userData.alarmHour
                components.minute = userData.alarmMinute
                
                let alarmDate = Calendar.current.date(from: components) ?? now
                let effectiveAlarmDate = (alarmDate < now.addingTimeInterval(-3600)) ? alarmDate.addingTimeInterval(86400) : alarmDate
                
                // 起床時間から「1時間」のタスクを生成するための目標時刻
                routineEndDate = effectiveAlarmDate.addingTimeInterval(3600)
                
                routeSummary = "本日の予定なし"
                estimatedTravelTime = "-- 分"
            }
            
            // 3. タスク調整
            adjustTasksForTraffic(newDepartureDate: routineEndDate)
            
            // 4. AI生成判定
            if forceRegenerate || !hasTodaysPlan {
                // ★修正: 予定があるかどうか(isBasedOnEvent)のフラグをAI生成処理に渡す
                await updateTasksViaAI(
                    departureTime: routineEndDate,
                    events: events,
                    isPremium: isPremium,
                    isBasedOnEvent: isBasedOnEvent, id: id
                )
                guard isCurrent(id) else { return }
                lastAIGenerationDate = Date()
            }
            
            // 5. 結果の反映
            applyDeparture(routineEndDate, isBasedOnEvent: isBasedOnEvent)
        }

    private func applyDeparture(_ routineEndDate: Date, isBasedOnEvent: Bool) {
        guard isBasedOnEvent, canUseCalendar else {
            dailyTasks.removeAll { $0.title == "出発" }
            return
        }
        let departureTime = Self.hhmmFormatter.string(from: routineEndDate)
        if let index = dailyTasks.firstIndex(where: { $0.title == "出発" }) {
            dailyTasks[index].time = departureTime
        } else {
            dailyTasks.append(MyTask(title: "出発", time: departureTime, duration: "0 min", source: "system"))
        }

        // 昼夕の予定をもとに午後に鳴らさない。朝の時間帯（3:00〜10:59）だけを反映する。
        let wakeUpDate = routineEndDate.addingTimeInterval(-3600)
        let comp = Calendar.current.dateComponents([.hour, .minute], from: wakeUpDate)
        guard wakeUpDate > Date(), let h = comp.hour, let m = comp.minute, (3..<11).contains(h) else { return }
        userData.alarmHour = h
        userData.alarmMinute = m
        userData.isAlarmActive = true
        save()
        scheduleMorningAlarm()
    }
    
    // ==========================================
    // MARK: - AIタスク生成 (フォールバック実装済み)
    // ==========================================
    
    // ==========================================
        // MARK: - AIタスク生成 (フォールバック実装済み)
        // ==========================================
        
        private func updateTasksViaAI(departureTime: Date, events: [EKEvent], isPremium: Bool, isBasedOnEvent: Bool, id: UUID) async {
            guard isCurrent(id), canUseCalendar || (events.isEmpty && !isBasedOnEvent) else { return }
            debugLog("🤖 AIタスク生成を開始...")
            
            guard let url = URL(string: "\(serverBaseURL)/suggest_tasks") else {
                debugLog("❌ URL生成失敗 -> フォールバック実行")
                generateFallbackTasks(departureTime: departureTime)
                return
            }
            
            // 天気情報の整形
            var weatherInfoForAI: WeatherInfoForAI? = nil
            if let raw = rawWeatherResponse {
                let main = WeatherInfoForAI.Main(temp: raw.main.temp)
                let weather = raw.weather.map { WeatherInfoForAI.Weather(description: $0.description) }
                weatherInfoForAI = WeatherInfoForAI(main: main, weather: weather)
            }
            
            // カレンダー情報の整形
            let calendarEventsForAI = events.map { event in
                CalendarEventForAI(
                    title: event.title ?? "予定",
                    start: AppState.aiDateTimeFormatter.string(from: event.startDate),
                    end: AppState.aiDateTimeFormatter.string(from: event.endDate)
                )
            }
            
            // マスタタスクの整形
            let masterTasksForAI = userData.masterTasks.map { MasterTaskForAI(title: $0) }
            let recentFeedback = userData.feedbackHistory.suffix(10).map {
                        TaskFeedbackForAI(title: $0.taskTitle, is_good: $0.isGood)
                    }
            // ★★★ 修正: 予定がない場合は、AIに出発タスクを作らせないようにプロンプト(文字列)で指示を出す ★★★
            let departureTimeStrForAI: String

            if isBasedOnEvent {
                departureTimeStrForAI = AppState.aiDateTimeFormatter.string(from: departureTime)
            } else {
                // Geminiに「予定がない」ことを教え込み、起床時間から1時間で完了するタスクのみを生成させる
                departureTimeStrForAI = "本日は予定なし。出発タスクは不要です。\(AppState.hhmmFormatter.string(from: departureTime))までに完了する約1時間の朝のルーティンを生成してください。"
            }
            
            let reqBody = TaskSuggestionRequest(
                weather_info: weatherInfoForAI,
                sleep_score: lastSleepScore,
                calendar_events: calendarEventsForAI,
                user_master_tasks: masterTasksForAI,
                departure_time: departureTimeStrForAI,
                is_premium: isPremium,
                feedback_history: Array(recentFeedback)
            )
            
            guard let httpBody = try? JSONEncoder().encode(reqBody) else {
                debugLog("❌ JSONエンコード失敗 -> フォールバック実行")
                generateFallbackTasks(departureTime: departureTime)
                return
            }
            
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let token = await getAuthToken() {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            guard isCurrent(id) else { return }
            request.httpBody = httpBody

            do {
                let (data, response) = try await calendarSession.data(for: request)
                guard isCurrent(id) else { return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else {
                    debugLog("⚠️ サーバーエラー(\(status)) -> フォールバック実行")
                    generateFallbackTasks(
                        departureTime: departureTime,
                        notice: status == 429
                            ? "今日のAI提案の回数を使い切ったので、いつもの順番で並べました"
                            : Self.aiUnavailableNotice
                    )
                    return
                }
                
                let suggestedTasks = try JSONDecoder().decode([MyTask].self, from: data)
                
                if suggestedTasks.isEmpty {
                    debugLog("⚠️ AIが空リストを返却 -> フォールバック実行")
                    generateFallbackTasks(
                        departureTime: departureTime,
                        notice: "AIの提案がうまく作れなかったので、いつもの順番で並べました"
                    )
                    return
                }
                
                var tasks = suggestedTasks
                for i in tasks.indices where userData.masterTasks.contains(tasks[i].title) {
                    tasks[i].source = "routine"
                }
                dailyTasks = tasks
                taskPlanNotice = nil
                EventTracker.shared.track(.tasksAI)
            } catch {
                guard isCurrent(id) else { return }
                debugLog("❌ AI通信エラー: \(error.localizedDescription) -> フォールバック実行")
                generateFallbackTasks(departureTime: departureTime)
            }
        }
    
    // ==========================================
    // MARK: - フォールバック機能 (自力生成)
    // ==========================================
    
    nonisolated static let aiUnavailableNotice = "AIに繋がらなかったので、いつもの順番で並べました"

    private func generateFallbackTasks(departureTime: Date, notice: String? = AppState.aiUnavailableNotice) {
        taskPlanNotice = notice
        EventTracker.shared.track(.tasksFallback)
        debugLog("🛡 フォールバック: マスタタスクからスケジュールを自動生成します")

        // 初期設定直後などマスタタスクが空でも、生成ボタンが行き止まりにならないよう
        // 基本の朝ルーティンを使う。ユーザーのマスタタスク自体は勝手に変更しない。
        // 基本ルーティンは日本人の朝の実態調査（実施率上位）に合わせる。
        let routineTitles = userData.masterTasks.isEmpty
            ? ["歯磨き・洗顔", "朝食", "着替え・身支度"]
            : userData.masterTasks

        if userData.masterTasks.isEmpty {
            debugLog("ℹ️ マスタタスクが空のため、基本ルーティンでフォールバックします")
        }

        var fallbackTasks: [MyTask] = []
        var currentTime = departureTime

        // マスタタスクを後ろ（出発直前）から順に配置していく
        for title in routineTitles.reversed() {
            let durationMin = Self.typicalDuration(for: title)
            let startTime = currentTime.addingTimeInterval(Double(-durationMin * 60))
            
            let task = MyTask(
                title: title,
                time: formatTime(startTime),
                duration: "\(durationMin) min",
                source: "routine"
            )
            
            fallbackTasks.insert(task, at: 0)
            currentTime = startTime
        }
        
        dailyTasks = fallbackTasks
        debugLog("✅ フォールバック完了: \(fallbackTasks.count)件のタスクを生成")
    }

    // 日本人の朝の実態調査に基づく所要時間の目安（分）。
    // タスク名にキーワードが含まれれば該当時間、無ければ従来どおり15分。
    private static func typicalDuration(for title: String) -> Int {
        let durationByKeyword: [(keyword: String, minutes: Int)] = [
            ("メイク", 15), ("化粧", 15),
            ("弁当", 15),
            ("シャワー", 15),
            ("朝食", 15), ("朝ご飯", 15),
            ("髪", 10), ("ヘア", 10),
            ("着替え", 5), ("身支度", 10),
            ("スキンケア", 5),
            ("髭", 5),
            ("歯", 5), ("洗顔", 5), ("顔を洗う", 5), ("洗面", 5),
            ("ゴミ", 5),
            ("コーヒー", 5), ("白湯", 3), ("水", 3),
            ("天気", 5), ("ニュース", 5)
        ]
        for entry in durationByKeyword where title.contains(entry.keyword) {
            return entry.minutes
        }
        return 15
    }
    
    // ==========================================
    // MARK: - スマート・トラフィック調整
    // ==========================================
    
    func adjustTasksForTraffic(newDepartureDate: Date) {
        guard let currentDepartureTask = dailyTasks.first(where: { $0.title == "出発" }),
              let oldDepartureDate = parseTime(currentDepartureTask.time) else { return }
        
        let diffSeconds = newDepartureDate.timeIntervalSince(oldDepartureDate)
        
        if diffSeconds >= -60 {
            return
        }
        
        debugLog("🚦 渋滞調整: \(Int(diffSeconds / 60))分 短縮します")
        var secondsToCut = abs(diffSeconds)
        let now = Date()
        var tasks = dailyTasks
        
        for i in (0..<tasks.count).reversed() {
            if secondsToCut <= 0 { break }
            let task = tasks[i]
            if task.title == "出発" { continue }
            if task.isCompleted { continue }
            
            if let taskTime = parseTime(task.time), taskTime <= now { continue }
            
            let durationStr = task.duration.replacingOccurrences(of: " min", with: "")
            guard let originalDurationMin = Int(durationStr) else { continue }
            let originalDurationSec = Double(originalDurationMin * 60)
            
            if task.source == "ai" {
                secondsToCut -= originalDurationSec
                tasks.remove(at: i)
                debugLog("   🗑 AIタスク削除: \(task.title)")
            } else {
                if originalDurationSec > 60 {
                    let cutAmount = min(secondsToCut, originalDurationSec - 60)
                    let newDurationMin = Int((originalDurationSec - cutAmount) / 60)
                    tasks[i].duration = "\(newDurationMin) min"
                    secondsToCut -= cutAmount
                    debugLog("   ✂️ ルーティン短縮: \(task.title) -> \(newDurationMin)分")
                }
            }
        }
        recalculateTaskTimes(&tasks)
        dailyTasks = tasks
    }
    
    private func recalculateTaskTimes(_ tasks: inout [MyTask]) {
        guard !tasks.isEmpty else { return }
        
        var runningTime: Date? = nil
        let formatter = AppState.hhmmFormatter

        if let firstTimeStr = tasks.first?.time,
           let date = formatter.date(from: firstTimeStr) {
            
            var comp = Calendar.current.dateComponents([.hour, .minute], from: date)
            let nowComp = Calendar.current.dateComponents([.year, .month, .day], from: Date())
            comp.year = nowComp.year; comp.month = nowComp.month; comp.day = nowComp.day
            runningTime = Calendar.current.date(from: comp)
        }
        
        guard var currentTime = runningTime else { return }
        
        for i in 0..<tasks.count {
            tasks[i].time = formatter.string(from: currentTime)
            let durationStr = tasks[i].duration.replacingOccurrences(of: " min", with: "")
            let durationMin = Double(durationStr) ?? 0
            currentTime = currentTime.addingTimeInterval(durationMin * 60)
        }
    }
    
    // ==========================================
    // MARK: - ハイブリッド交通監視
    // ==========================================
    
    func startMorningTrafficMonitoring(isPremium: Bool) {
        stopMorningTrafficMonitoring()
        guard isPremium, canUseCalendar else { return }
        
        let mode = userData.travelMode
        let interval: TimeInterval = (mode == "transit") ? 900 : 300
        
        debugLog("☀️ [Monitor] 開始: \(mode) / \(Int(interval/60))分間隔")
        
        let id = revision
        morningTrafficTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self, timer.isValid, self.isCurrent(id), self.canUseCalendar else { return }
                self.trafficTask?.cancel()
                self.trafficTask = Task { await self.checkTrafficDuringRoutine(id: id) }
            }
        }
    }
    
    func stopMorningTrafficMonitoring() {
        morningTrafficTimer?.invalidate()
        morningTrafficTimer = nil
        trafficTask?.cancel()
        trafficTask = nil
    }

    private func checkTrafficDuringRoutine(id: UUID) async {
        guard isCurrent(id), canUseCalendar, let targetTask = dailyTasks.first(where: { $0.title == "出発" }),
              let currentDepartureTime = parseTime(targetTask.time) else { return }
        
        if Date() > currentDepartureTime {
            stopMorningTrafficMonitoring()
            return
        }
        
        let events = calendarManager.fetchTodayAndTomorrowEvents(linked: userData.calendarLinked)
        guard let targetEvent = events.filter({ $0.startDate > Date() && !$0.isAllDay }).sorted(by: { $0.startDate < $1.startDate }).first,
              let location = targetEvent.location, !location.isEmpty,
              let currentLoc = locationManager.lastKnownLocation else { return }
        
        var newTravelSeconds: Int? = nil
        
        // 電車も含め、出発までの再計算は端末内の MapKit で行う（Google は日本の電車経路に非対応）
        newTravelSeconds = await MapKitHelper.calculateTravelTime(from: currentLoc, to: location, mode: userData.travelMode) {
            self.isCurrent(id) && self.canUseCalendar
        }

        guard isCurrent(id), let travelSeconds = newTravelSeconds else { return }
        let newDepartureDate = targetEvent.startDate.addingTimeInterval(-Double(travelSeconds))
        let diffSeconds = newDepartureDate.timeIntervalSince(currentDepartureTime)
        
        if diffSeconds < -300 {
            await MainActor.run {
                guard isCurrent(id) else { return }
                if userData.travelMode == "transit" {
                    self.emergencyMessage = "⚠️ 電車遅延の可能性！早めの行動を"
                    self.isEmergencyScheduleShift = true
                } else {
                    self.adjustTasksForTraffic(newDepartureDate: newDepartureDate)
                    self.emergencyMessage = "⚠️ 渋滞発生！時間を自動調整しました"
                    self.isEmergencyScheduleShift = true
                }
                self.estimatedTravelTime = "\(travelSeconds / 60) 分"
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) { self.isEmergencyScheduleShift = false }
            }
        }
    }
    
    // ==========================================
    // MARK: - アラーム停止と二度寝防止
    // ==========================================

    func stopAlarm(isPremium: Bool) {
        // 最後の再鳴動が長引いて確認期限を過ぎても、5回を新たに予約しない。
        let isFollowUp = isSnoozeRinging || !SnoozeGuard.shared.shouldStart(alarmKey: userData.alarmKey)
        silenceAlarm()
        // 毎日繰り返し予約は残し、現在鳴っている回だけを停止する。
        // cancelMorningAlarm() を呼ぶと翌日以降も消えてしまう。
        try? AlarmManager.shared.stop(id: Self.morningAlarmID)
        SnoozeGuard.shared.stopRinging()
        guard canUseApp, let session = consentSession else { return }
        if isFollowUp, let plan = SnoozeGuard.shared.plan, plan.needsMorningSetup {
            finalizeSleepReport(end: plan.startedAt)
        } else {
            finalizeSleepReport()
        }

        // 二度寝防止で鳴った分を止めたときは、朝の段取りを作り直さない（終えたタスクが消え、AIの回数も減るため）
        if !isFollowUp { lastAIGenerationDate = nil }
        Task { @MainActor [weak self] in
            guard let self, self.consentSession == session else { return }
            // 通信より先に予約する。直後に画面を閉じても、圏外でも、次のアラームは鳴る
            if !isFollowUp {
                await SnoozeGuard.shared.begin(
                    alarmKey: self.userData.alarmKey,
                    departure: Self.localDeparture(in: self.userData, calendar: self.calendarManager),
                    fromLockScreen: false)
            }
            guard self.consentSession == session else { return }
            SnoozeGuard.shared.morningSetupDone()
            self.watchSnoozeGuard()
            if !isFollowUp || !self.hasTodaysPlan {
                await self.refreshSmartSchedule(isPremium: isPremium, forceRegenerate: true)
            }
            guard self.consentSession == session else { return }
            self.trimSnoozeGuard()
        }
    }

    /// ロック画面でアラームを止めたあと、最初にアプリを開いたとき。アプリ内で止めたときと同じ朝の用意をする
    func continueAfterLockScreenStop(isPremium: Bool) {
        guard canUseApp, let session = consentSession, !isAlarmRinging, let plan = SnoozeGuard.shared.plan else { return }
        if SnoozeGuard.shared.isActive || plan.needsMorningSetup { watchSnoozeGuard() }
        // 朝の準備は予約数・確認期限とは独立。停止時刻で集計し、二度目の復帰では繰り返さない。
        guard plan.needsMorningSetup else { return }
        SnoozeGuard.shared.morningSetupDone()
        guard sleepSessionStart.map({ $0 <= plan.startedAt }) ?? true else { return }
        silenceAlarm()
        finalizeSleepReport(end: plan.startedAt)
        guard !hasTodaysPlan else { return }
        Task { @MainActor [weak self] in
            guard let self, self.consentSession == session else { return }
            await self.refreshSmartSchedule(isPremium: isPremium, forceRegenerate: true)
            guard self.consentSession == session else { return }
            self.trimSnoozeGuard()
        }
    }

    private func silenceAlarm() {
        isSnoozeRinging = false
        isAlarmRinging = false
        isSmartAlarmWindow = false
        smartAlarmTriggered = false
        isAlarmFinished = true
        alarmEffectsTask?.cancel()
        audioPlayer?.stop()
        selectedTab = 0
        sensorManager.stopDetection()
        Task { soundAnalyzer.stopAnalyzing() }
    }

    private var hasTodaysPlan: Bool {
        guard !dailyTasks.isEmpty, let made = lastAIGenerationDate else { return false }
        return Calendar.current.isDateInToday(made)
    }

    /// アプリを開いたまま寝てしまったとき用に、予約と同じ時刻にアプリの中でも鳴らす
    private func watchSnoozeGuard() {
        snoozeGuardTask?.cancel()
        snoozeGuardTask = Task { @MainActor [weak self] in
            await SnoozeGuard.shared.waitForReservations()
            while !Task.isCancelled, let next = SnoozeGuard.shared.plan?.nextRing(after: Date()) {
                do { try await Task.sleep(for: .seconds(next.timeIntervalSinceNow)) } catch { return }
                guard !Task.isCancelled, let self, self.canUseApp, SnoozeGuard.shared.isActive else { return }
                // 裏で止まっていて、あとでアプリを開いたときに動き出した分は鳴らさない（外出先で鳴るのを防ぐ）
                guard Date().timeIntervalSince(next) < 30,
                      SnoozeGuard.shared.plan?.rings.contains(next) == true,
                      !self.isAlarmRinging else { continue }
                self.isAlarmRinging = true
                self.startAlarmEffects(isSnooze: true)
            }
        }
    }

    /// 家を出る時刻より後には鳴らさない
    func trimSnoozeGuard() {
        guard canUseCalendar, let task = dailyTasks.first(where: { $0.title == "出発" }),
              let departure = parseTime(task.time) else { return }
        SnoozeGuard.shared.trim(after: departure)
    }

    /// 起きたと確認できた、または「今日はもう鳴らさない」
    func finishSnoozeGuard() {
        snoozeGuardTask?.cancel()
        snoozeGuardTask = nil
        if isSnoozeRinging { silenceAlarm() }
        SnoozeGuard.shared.finish()
    }

    /// 通信なしで分かる、家を出る時刻。今日の段取りがあればそこから、なければ端末のカレンダーと
    /// 前に測った移動時間から出す（アプリを開かずにロック画面で止めた朝のため）
    static func localDeparture(in data: UserData, calendar: CalendarManager) -> Date? {
        guard data.hasConsented, data.calendarLinked, calendar.hasFullAccess else { return nil }
        let now = Date()
        if data.lastScheduleDate == dayKey(now),
           let time = data.dailyTasks.first(where: { $0.title == "出発" })?.time {
            let parts = time.split(separator: ":").compactMap { Int($0) }
            if parts.count == 2,
               let departure = Calendar.current.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: now),
               departure > now {
                return departure
            }
        }
        guard let event = calendar.firstTimedEvent(on: now, after: now, linked: data.calendarLinked) else { return nil }
        let saved = UserDefaults.standard.integer(forKey: lastTravelSecondsKey)
        // 場所のない予定は、refreshSmartSchedule と同じく30分とみなす
        let travel = (event.location ?? "").isEmpty || saved <= 0 ? 1800 : saved
        return event.startDate.addingTimeInterval(-Double(travel))
    }

    // ==========================================
    // MARK: - API通信 (天気・交通)
    // ==========================================
    private func getAuthToken() async -> String? {
        guard let user = Auth.auth().currentUser else { return nil }
        return try? await user.getIDToken()
    }
    
    // 経路の URL や AI の応答に予定が含まれるため、共有キャッシュには載せない。
    private let calendarSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private func fetchTravelTime(origin: String, destination: String, mode: String, isPremium: Bool, id: UUID) async -> Int {
        guard isCurrent(id), canUseCalendar else { return 1800 }
        // 電車は Google Maps の API が日本の経路に対応していない（常に経路不明になる）。
        // Apple の MapKit は日本の電車の所要時間を出せるので、電車は無料・Pro とも端末内で計算する。
        // Google は渋滞を反映できる車・徒歩にだけ使う（docs/decisions C-5）
        if !isPremium || mode == "transit" {
            if let currentLoc = locationManager.lastKnownLocation {
                let travel = await MapKitHelper.calculateTravelTime(from: currentLoc, to: destination, mode: mode) {
                    self.isCurrent(id) && self.canUseCalendar
                }
                guard isCurrent(id) else { return 1800 }
                if let seconds = travel {
                    routeSummary = "予想時間 (MapKit)"
                    estimatedTravelTime = "\(seconds / 60) 分"
                    UserDefaults.standard.set(seconds, forKey: Self.lastTravelSecondsKey)
                    return seconds
                }
            }
            // 経路が取れなかった場合も「確認中…」のまま放置せず、目安値を表示する
            routeSummary = "経路不明・目安"
            estimatedTravelTime = "30 分"
            return 1800
        }
        
        // .urlQueryAllowed は & や + をエスケープしないため、住所に含まれるとクエリが壊れる。
        // URLComponents で組み立て、+ も明示的にエスケープする
        guard var components = URLComponents(string: "\(serverBaseURL)/get_travel_time") else { return 1800 }
        components.queryItems = [
            URLQueryItem(name: "origin", value: origin),
            URLQueryItem(name: "destination", value: destination),
            URLQueryItem(name: "mode", value: mode),
        ]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { return 1800 }
        
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        if let token = await getAuthToken() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        guard isCurrent(id) else { return 1800 }

        do {
            let (data, response) = try await calendarSession.data(for: request)
            guard isCurrent(id), (response as? HTTPURLResponse)?.statusCode == 200 else { return 1800 }
            
            struct Response: Decodable { let duration_seconds: Int; let has_delay: Bool; let summary: String }
            let res = try JSONDecoder().decode(Response.self, from: data)
            
            isTrafficDelayDetected = res.has_delay
            routeSummary = res.summary
            estimatedTravelTime = "\(res.duration_seconds / 60) 分"
            UserDefaults.standard.set(res.duration_seconds, forKey: Self.lastTravelSecondsKey)
            return res.duration_seconds
        } catch { return 1800 }
    }
    
    func fetchWeatherForCurrentLocation() async {
        guard canUseApp, let session = consentSession, let loc = locationManager.lastKnownLocation else { return }
        let urlString = "\(serverBaseURL)/get_weather?lat=\(loc.latitude)&lon=\(loc.longitude)"
        guard let url = URL(string: urlString) else { return }

        // サーバ側で全エンドポイント認証必須にしているため、天気にもトークンを付ける
        var request = URLRequest(url: url)
        if let token = await getAuthToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        guard !Task.isCancelled, session == consentSession else { return }
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled, session == consentSession else { return }
            let decoded = try JSONDecoder().decode(WeatherResponse.self, from: data)
            self.rawWeatherResponse = decoded
            
            await MainActor.run {
                            guard session == self.consentSession else { return }
                            self.currentTempFeelsLike = String(format: "%.1f°C", decoded.main.feels_like)
                            
                            let iconCode = decoded.weather.first?.icon ?? "01d"
                            let isNight = iconCode.hasSuffix("n")
                            
                            // ★★★ 修正: 昼と夜でアイコンの扱いを完全に分ける ★★★
                            self.isWeatherIconSystem = isNight
                            
                            if isNight {
                                // 【夜】 洗練されたシステムアイコンを使用
                                self.backgroundImageName = "image-space-background"
                                if iconCode.contains("09") || iconCode.contains("10") || iconCode.contains("11") {
                                    self.weatherIconName = "cloud.rain.fill"
                                } else if iconCode.contains("03") || iconCode.contains("04") || iconCode.contains("50") {
                                    self.weatherIconName = "cloud.fill"
                                } else if iconCode.contains("13") {
                                    self.weatherIconName = "snowflake"
                                } else {
                                    self.weatherIconName = "moon.stars.fill"
                                }
                            } else {
                                // 【昼】 元のポップで可愛いアセットを使用
                                if iconCode.contains("09") || iconCode.contains("10") || iconCode.contains("11") {
                                    self.backgroundImageName = "bg_rainy"
                                    self.weatherIconName = "weather_rainy" // ※雨の画像名に合わせてください
                                } else if iconCode.contains("03") || iconCode.contains("04") || iconCode.contains("50") {
                                    self.backgroundImageName = "bg_cloudy"
                                    self.weatherIconName = "weather_cloudy" // ※曇りの画像名に合わせてください
                                } else if iconCode.contains("13") {
                                    self.backgroundImageName = "bg_cloudy"
                                    self.weatherIconName = "weather_snow" // ※雪の画像名に合わせてください
                                } else {
                                    self.backgroundImageName = "bg_sunny"
                                    self.weatherIconName = "weather_sunny" // ※晴れの画像名
                                }
                            }
                            
                            debugLog("🌤 天気更新: \(iconCode) -> 昼夜フラグ: \(self.isWeatherIconSystem ? "夜(システム)" : "昼(オリジナル)")")
                        }
        } catch {
            debugLog("❌ 天気取得エラー: \(error)")
        }
    }
    
    // ==========================================
    // MARK: - 保存・読み込み (安全策付き)
    // ==========================================
    
    private static func getSaveURL(appGroupID: String) -> URL? {
        if let sharedURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?.appendingPathComponent("my_routines.json") {
            return sharedURL
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("my_routines.json")
    }
    
    /// "yyyy-MM-dd" の日付キー。dailyTasks が「今日の分か」の判定に使う。
    private static func dayKey(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// dailyTasks の変更を userData に写して保存する（didSet から呼ばれる）。
    private func persistDailyTasks() {
        userData.dailyTasks = dailyTasks
        userData.lastScheduleDate = AppState.dayKey(Date())
        save()
    }

    func save(reloadWidgets: Bool = true) {
        // 初期設定の途中では保存しない。削除後の古い画面の onDismiss も同じ。
        guard canUseApp, let url = AppState.getSaveURL(appGroupID: appGroupID) else { return }
        do {
            let encoded = try JSONEncoder().encode(userData)
            try encoded.write(to: url, options: .atomic)
            // アラーム時刻の変更をホーム画面ウィジェットに即反映
            if reloadWidgets {
                WidgetCenter.shared.reloadAllTimelines()
            }
        } catch { debugLog("❌ 保存エラー: \(error)") }
    }
    
    static func loadUserData(appGroupID: String) -> UserData? {
        guard let url = getSaveURL(appGroupID: appGroupID),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(UserData.self, from: data)
    }

    /// Siri/App IntentがApp Groupのタスクを更新した後、フォアグラウンド復帰時に取り込む。
    func reloadSharedUserData() {
        guard canUseApp else { return }
        guard let loaded = AppState.loadUserData(appGroupID: appGroupID), loaded.hasConsented else {
            needsOnboarding = true
            withdrawOnboardingConsent()
            return
        }
        // 共有ファイルの古いコピーで、アプリで解除した連携を復活させない。
        if loaded.calendarLinked != userData.calendarLinked || (loaded.calendarLinked && !calendarManager.hasFullAccess) {
            unlinkCalendar()
            return
        }
        userData = loaded
        movementThreshold = loaded.movementThreshold
        if loaded.lastScheduleDate == AppState.dayKey(Date()) {
            dailyTasks = loaded.dailyTasks
        } else {
            dailyTasks = []
        }
    }

    // MARK: - アカウント削除
    @Published private(set) var isDeletingAccount = false
    private var pendingSignOutUID: String?

    /// 確認画面を開いた時のアカウントだけを対象にする。画面が開き直されても二重送信しない。
    func deleteAccount(for uid: String) async throws {
        let auth = Auth.auth()
        guard !isDeletingAccount, canUseApp || pendingSignOutUID == uid else { throw URLError(.cancelled) }
        guard !uid.isEmpty, auth.currentUser?.uid == uid else { throw URLError(.userAuthenticationRequired) }
        isDeletingAccount = true
        EventTracker.shared.deletionPending = true
        accountID = UUID()
        invalidateSchedule()
        clearBedtimeReminders()
        defer {
            isDeletingAccount = false
            // 削除済みでサインアウトだけが残る間は、同期や通知を再開しない。
            EventTracker.shared.deletionPending = deletionPending
            if canUseApp, auth.currentUser?.uid == uid { scheduleBedtimeReminder() }
        }

        // サーバーで削除済みならトークンを再取得できないことがある。
        // サインアウトだけ失敗した場合、同じUIDで再確認した時に限りそこから再開する。
        if pendingSignOutUID != uid {
            pendingSignOutUID = nil
            try await deleteRemoteAccount(for: uid)
            guard auth.currentUser?.uid == uid else { throw URLError(.userAuthenticationRequired) }
            pendingSignOutUID = uid
        }
        try Task.checkCancellation()
        try auth.signOut()
        guard auth.currentUser == nil else { throw URLError(.userAuthenticationRequired) }
        pendingSignOutUID = nil
        // 匿名アカウントを作り直すのは、次に利用に同意したとき。
        resetAllUserData()
    }

    private func deleteRemoteAccount(for uid: String) async throws {
        struct DeletionResponse: Decodable { let status: String }
        guard var request = await StelliseAPI.authorizedRequest(path: "/delete_account", method: "DELETE", for: uid),
              Auth.auth().currentUser?.uid == uid else { throw URLError(.userAuthenticationRequired) }
        // 複数の保存先の削除を待つため、従来の URLRequest の待ち時間を保つ。
        request.timeoutInterval = 60
        try Task.checkCancellation()
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url, http.statusCode == 200,
              try JSONDecoder().decode(DeletionResponse.self, from: data).status == "deleted" else {
            throw URLError(.badServerResponse)
        }
    }

    /// アカウント削除時に端末内の全ユーザーデータを消去する
    func resetAllUserData() {
        needsOnboarding = true
        showFirstPlanPreview = false
        accountID = UUID()
        invalidateSchedule()
        clearBedtimeReminders()
        pauseTaskSequence()
        silenceAlarm()
        EventTracker.shared.reset()
        cancelMorningAlarm()
        snoozeGuardTask?.cancel()
        snoozeGuardTask = nil
        SnoozeGuard.shared.reset()
        UserDefaults.standard.removeObject(forKey: Self.lastTravelSecondsKey)
        userData = UserData()
        sleepSessionStart = nil
        nightlySnoreCount = 0
        nightlyMovementCount = 0
        pendingSleepReportModal = false
        rawWeatherResponse = nil
        currentLocationManager = nil
        calendarManager = CalendarManager()
        clearRoute()
        movementThreshold = userData.movementThreshold
        dailyTasks = []
        lastSleepScore = 0
        lastSleepSummary = nil
        lastSleepAdvice = nil
        lastAIGenerationDate = nil
        MorningChallenge.shared.reset()
        UserDefaults.standard.removeObject(forKey: "didDismissMorningHint")
        if let url = AppState.getSaveURL(appGroupID: appGroupID) {
            try? FileManager.default.removeItem(at: url)
        }
    }
    
    // ==========================================
    // MARK: - センサー・アラーム・その他
    // ==========================================
    private func setupSensorLink() {
        sensorManager.$isFaceDown
            .receive(on: RunLoop.main)
            .assign(to: \.isFaceDown, on: self)
            .store(in: &cancellables)
            
        sensorManager.onMovementDetected = { [weak self] intensity in
            self?.handleMovement(intensity)
        }
        soundAnalyzer.$lastDetectedSound
                    .receive(on: RunLoop.main)
                    .sink { [weak self] detectedSound in
                        if let sound = detectedSound {
                            self?.handleSoundDetection(sound)
                        }
                    }
                    .store(in: &cancellables)
    }
    
    func handleMovement(_ intensity: Double) {
        // 夜間セッション中は体動を記録（睡眠レポート用）
        if sleepSessionStart != nil {
            nightlyMovementCount += 1
            userData.nightlyMovementCount = nightlyMovementCount
            save(reloadWidgets: false)
        }

        guard isSmartAlarmWindow, !smartAlarmTriggered else { return }
        debugLog("💤 浅い睡眠検知 -> スマートアラーム発動")
        smartAlarmTriggered = true
        isAlarmRinging = true
        startAlarmEffects()
    }
    func handleSoundDetection(_ sound: String) {
            // 夜間セッション中はいびきを記録（睡眠レポート用）
            if sound == "Snoring", sleepSessionStart != nil {
                nightlySnoreCount += 1
                userData.nightlySnoreCount = nightlySnoreCount
                save(reloadWidgets: false)
            }

            guard isSmartAlarmWindow, !smartAlarmTriggered else { return }
            
            // 覚醒の兆候とみなす音
            let triggerSounds = ["Cough", "Speech", "Gasp"]
            
            if triggerSounds.contains(sound) {
                debugLog("🎤 音声検知(\(sound)) -> スマートアラーム発動")
                smartAlarmTriggered = true
                isAlarmRinging = true
                startAlarmEffects()
            }
        }
    
    /// 料金画面から同意画面へ戻り、チェックを外した場合も保留中の処理を無効にする。
    func withdrawOnboardingConsent() {
        guard needsOnboarding else { return }
        userData.hasConsented = false
        accountID = UUID()
        showFirstPlanPreview = false
        EventTracker.shared.reset()
        unlinkCalendar()
    }

    @discardableResult
    func requestCalendarLink() async -> Bool {
        guard !deletionPending else { return false }
        let id = revision
        let granted = await calendarManager.requestAccess()
        guard id == revision, !Task.isCancelled, !deletionPending else { return false }
        if granted { linkAuthorizedCalendar() } else { unlinkCalendar() }
        return true
    }

    func linkAuthorizedCalendar() {
        guard !deletionPending else { return }
        guard calendarManager.hasFullAccess else { unlinkCalendar(); return }
        userData.calendarLinked = true
        guard canUseApp else { return }
        save()
        scheduleBedtimeReminder()
    }

    private func clearRoute() {
        routeSummary = "本日の予定なし"
        estimatedTravelTime = "-- 分"
        isTrafficDelayDetected = false
        isEmergencyScheduleShift = false
        emergencyMessage = ""
        taskPlanNotice = nil
    }

    func unlinkCalendar() {
        invalidateSchedule()
        calendarManager = CalendarManager()
        clearBedtimeReminders()
        UserDefaults.standard.removeObject(forKey: Self.lastTravelSecondsKey)
        clearRoute()
        pauseTaskSequence()
        userData.clearCalendarPlan()
        lastAIGenerationDate = nil
        dailyTasks = userData.dailyTasks
        guard canUseApp else { return }
        scheduleBedtimeReminder()
    }

    func finishOnboarding(didLinkCalendar: Bool) async {
        guard needsOnboarding, let session = consentSession else { return }
        if !didLinkCalendar || !calendarManager.hasFullAccess { unlinkCalendar() }
        withAnimation {
            needsOnboarding = false
            selectedTab = 1
        }
        save()
        EventTracker.shared.track(.onboardingDone)
        EventTracker.shared.trackOncePerDay(.appOpen)
        // 位置情報はホーム表示「後」に要求する（天気・出発時刻に使う文脈が伝わる位置。
        // ペイウォールや遷移アニメーションに権限ダイアログを重ねない）
        _ = try? await locationManager.requestLocation()
        // 位置が分かってから、明日の朝の段取りを1回作って見せる（入れた日に AI の段取りを体験できるように）
        guard canUseApp, consentSession == session else { return }
        showFirstPlanPreview = true
    }
    
    func startNextIncompleteTask(fromIndex index: Int) {
        pauseTaskSequence()
        guard index < dailyTasks.count else { return }
        let task = dailyTasks[index]
        self.activeTaskID = task.id
        
        let durationStr = task.duration.replacingOccurrences(of: " min", with: "")
        let minutes = Int(durationStr) ?? 5
        self.activeTaskRemainingSeconds = minutes * 60
        
        self.taskTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickTaskTimer()
            }
        }
    }
    
    func pauseTaskSequence() {
        taskTimer?.invalidate()
        taskTimer = nil
        self.activeTaskID = nil
    }
    
    private func tickTaskTimer() {
        if activeTaskRemainingSeconds > 0 {
            activeTaskRemainingSeconds -= 1
        } else {
            pauseTaskSequence()
        }
    }
    
    func startAlarmEffects(isSnooze: Bool = false) {
            isSnoozeRinging = isSnooze
            // 睡眠音を先に止めてからアラーム用セッションを設定
            sleepSoundManager.prepareForAlarm()
            configureAudioSession()

            alarmEffectsTask?.cancel()
            playAlarmSound()
            
            alarmEffectsTask = Task.detached(priority: .userInitiated) {
                while !Task.isCancelled {
                    AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    
    private func playAlarmSound() {
        if let soundURL = Bundle.main.url(forResource: "alarm", withExtension: "mp3") {
            do {
                audioPlayer = try AVAudioPlayer(contentsOf: soundURL)
                audioPlayer?.numberOfLoops = -1
                audioPlayer?.volume = 1.0
                audioPlayer?.prepareToPlay()
                audioPlayer?.play()
                return
            } catch { }
        }
        AudioServicesPlaySystemSound(1005)
    }
    
    
    func resetNightlyState() async {
        isAlarmRinging = false
        smartAlarmTriggered = false
        isSmartAlarmWindow = false
    }

    // ==========================================
    // MARK: - 睡眠レポート（端末内で算出）
    // ==========================================

    /// 就寝モニタリング開始時に呼ぶ。既にセッション中なら何もしない。
    func startNightSession() {
        guard canUseApp, sleepSessionStart == nil else { return }
        EventTracker.shared.trackOncePerDay(.nightStarted)
        sleepSessionStart = Date()
        nightlySnoreCount = 0
        nightlyMovementCount = 0
        userData.sleepSessionStart = sleepSessionStart
        userData.nightlySnoreCount = 0
        userData.nightlyMovementCount = 0
        save(reloadWidgets: false)
        debugLog("🌙 睡眠セッション開始: いびき・体動の記録をリセット")
    }

    /// アラーム停止時に呼ぶ。夜間に集計したいびき・体動からスコアを算出する。
    private func finalizeSleepReport(end: Date = Date()) {
        guard let start = sleepSessionStart, start <= end else { return }
        sleepSessionStart = nil

        let hours = end.timeIntervalSince(start) / 3600
        // 就床10分未満（動作確認など）はレポート対象にしない
        guard hours >= (10.0 / 60.0) else {
            userData.sleepSessionStart = nil
            userData.nightlySnoreCount = 0
            userData.nightlyMovementCount = 0
            save(reloadWidgets: false)
            return
        }

        let movementsPerHour = Double(nightlyMovementCount) / max(hours, 0.1)

        var score = 100
        score -= min(30, Int(movementsPerHour * 3))   // 寝返りが多い＝浅い眠り（最大-30）
        score -= min(20, nightlySnoreCount / 5)       // いびき（最大-20）
        if hours < 6 {
            score -= min(25, Int((6 - hours) * 8))    // 睡眠時間不足（最大-25）
        } else if hours > 9.5 {
            score -= 5                                // 寝すぎ
        }
        lastSleepScore = max(30, min(100, score))

        let hoursText = String(format: "%.1f", hours)
        lastSleepSummary = "就床時間は約\(hoursText)時間。体動を\(nightlyMovementCount)回、いびきを\(nightlySnoreCount)回検知しました。"
        lastSleepAdvice = makeSleepAdvice(hours: hours, movementsPerHour: movementsPerHour, snores: nightlySnoreCount)
        let report = SleepReport(
            date: end,
            startDate: start,
            endDate: end,
            score: lastSleepScore,
            movementCount: nightlyMovementCount,
            snoreCount: nightlySnoreCount,
            summary: lastSleepSummary ?? "",
            advice: lastSleepAdvice ?? ""
        )
        userData.sleepReports.append(report)
        userData.sleepReports = Array(userData.sleepReports.sorted { $0.date < $1.date }.suffix(30))
        userData.sleepSessionStart = nil
        userData.nightlySnoreCount = 0
        userData.nightlyMovementCount = 0
        save(reloadWidgets: false)
        pendingSleepReportModal = true

        debugLog("📊 睡眠レポート確定: score=\(lastSleepScore), 体動=\(nightlyMovementCount), いびき=\(nightlySnoreCount)")
    }

    private func makeSleepAdvice(hours: Double, movementsPerHour: Double, snores: Int) -> String {
        if hours < 6 {
            return "睡眠時間が6時間を下回っています。今夜は30分早く就寝してみましょう。"
        }
        if snores >= 20 {
            return "いびきが多く検知されました。横向きで寝る・寝る前の飲酒を控えるなどを試してみてください。"
        }
        if movementsPerHour >= 8 {
            return "寝返りが多め。寝室の温度や寝具を見直すと、眠りが深くなるかもしれません。"
        }
        return "良い睡眠リズムです。この調子で同じ時刻の就寝・起床を続けましょう。"
    }
    
    // ==========================================
    // MARK: - ヘルパー関数
    // ==========================================
        
    func parseTime(_ timeStr: String) -> Date? {
            guard let date = AppState.hhmmFormatter.date(from: timeStr) else { return nil }
            var comp = Calendar.current.dateComponents([.hour, .minute], from: date)
            let now = Date()
            let nowComp = Calendar.current.dateComponents([.year, .month, .day], from: now)
            comp.year = nowComp.year; comp.month = nowComp.month; comp.day = nowComp.day
            
            guard let parsedDate = Calendar.current.date(from: comp) else { return nil }
            
            // 8時間以上前なら翌日扱い（例: 15:00に "06:00" → 翌朝 06:00）
            if parsedDate.timeIntervalSince(now) < -28800 { // 8時間 = 28800秒
                return parsedDate.addingTimeInterval(86400)
            }
            
            return parsedDate
        }
    
    
    func formatTime(_ date: Date) -> String {
        return AppState.hhmmFormatter.string(from: date)
    }
    
        // ★追加: task.duration (例: "15 min") から数値(15)だけを抜き出す
        func extractDurationMinutes(from durationStr: String) -> Double {
            let durationText = durationStr.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
            return Double(durationText) ?? 5.0 // デフォルト5分
        }
    
    
    // ==========================================
    // MARK: - AlarmKit (バックグラウンドアラーム)
    // ==========================================

    /// AlarmKit の使用許可をユーザーに求める
    func requestNotificationPermission() {
        guard canUseApp, let session = consentSession else { return }
        Task {
            guard session == consentSession else { return }
            do {
                _ = try await AlarmManager.shared.requestAuthorization()
                debugLog("✅ AlarmKit: 許可が得られました")
            } catch {
                debugLog("❌ AlarmKit: 許可エラー: \(error.localizedDescription)")
            }
        }
    }

    /// AlarmKit で朝のアラームをスケジュールする
    func scheduleMorningAlarm() {
        guard canUseApp, let session = consentSession else { return }
        let previous = morningAlarmTask
        cancelMorningAlarm()
        // アラーム変更のたびに就寝リマインダーも追従させる（アラームOFF時は内部で解除される）
        scheduleBedtimeReminder()
        guard userData.isAlarmActive else { return }

        morningAlarmTask = Task {
            await previous?.value
            guard !Task.isCancelled, consentSession == session, userData.isAlarmActive else { return }
            do {
                // 未許可の場合はここで権限を要求してから予約
                if AlarmManager.shared.authorizationState != .authorized {
                    let state = try await AlarmManager.shared.requestAuthorization()
                    guard state == .authorized else {
                        debugLog("⚠️ AlarmKit: 権限が得られなかったためアラームを予約しません")
                        return
                    }
                }
                guard !Task.isCancelled, consentSession == session, userData.isAlarmActive else { return }
                let alert = AlarmPresentation.Alert(title: "⏰ 起きる時間です！")
                let presentation = AlarmPresentation(alert: alert)
                let attributes = AlarmAttributes<StelliSeAlarmMetadata>(
                    presentation: presentation,
                    tintColor: .purple
                )
                let configuration = AlarmManager.AlarmConfiguration<StelliSeAlarmMetadata>.alarm(
                    schedule: .relative(.init(
                        time: .init(hour: userData.alarmHour, minute: userData.alarmMinute),
                        repeats: .weekly([.sunday, .monday, .tuesday, .wednesday, .thursday, .friday, .saturday])
                    )),
                    attributes: attributes,
                    // ロック画面で止めたときも二度寝防止を始める
                    stopIntent: StopMorningAlarmIntent()
                )
                _ = try await AlarmManager.shared.schedule(id: Self.morningAlarmID, configuration: configuration)
                guard !Task.isCancelled, consentSession == session, userData.isAlarmActive else {
                    try? AlarmManager.shared.cancel(id: Self.morningAlarmID)
                    return
                }
                UserDefaults.standard.set(true, forKey: Self.alarmHasStopIntentKey)
                debugLog("✅ AlarmKit: 毎日 \(userData.alarmHour):\(userData.alarmMinute) にセット完了")
            } catch {
                debugLog("❌ AlarmKit: アラームのセット失敗: \(error.localizedDescription)")
            }
        }
    }

    private static let alarmHasStopIntentKey = "morningAlarmHasStopIntent"

    /// 1.4 までに予約したアラームには「止めたときの処理」が付いていないので、更新後に1回だけ予約し直す
    func upgradeMorningAlarmIfNeeded() {
        guard !needsOnboarding, !isAlarmRinging, userData.isAlarmActive,
              !UserDefaults.standard.bool(forKey: Self.alarmHasStopIntentKey),
              AlarmManager.shared.authorizationState == .authorized else { return }
        scheduleMorningAlarm()
    }

    /// 就寝リマインダー通知をスケジュールする（アラーム時刻の8時間30分前・毎日repeat）
    /// 夜の「明日の作戦」通知（アラーム時刻の8時間30分前）。
    /// 毎日同じ文面を繰り返す通知だと読まれなくなるので、この先3晩ぶんを、それぞれ翌朝の予定から作る。
    /// アプリを開くたびに作り直す（docs/growth 2-2 ③）。
    func scheduleBedtimeReminder() {
        let previous = reminderTask
        clearBedtimeReminders(removeDelivered: false)
        guard canUseApp, userData.isBedtimeReminderEnabled, userData.isAlarmActive else { return }
        let id = revision
        reminderTask = Task { @MainActor in
            // 同じ通知番号の古い add が後から完了しても、新しい予約を上書きしない。
            await previous?.value
            guard isCurrent(id) else { return }
            let center = UNUserNotificationCenter.current()
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound, .badge]),
                      isCurrent(id) else { return }
                for request in bedtimeRequests() {
                    guard isCurrent(id) else { return }
                    do { try await center.add(request) }
                    catch { debugLog("就寝リマインダー登録失敗: \(error.localizedDescription)") }
                    if !isCurrent(id) {
                        removeBedtimeRequests(removeDelivered: true)
                        return
                    }
                }
            } catch { debugLog("就寝リマインダー権限エラー: \(error.localizedDescription)") }
        }
    }

    private func clearBedtimeReminders(removeDelivered: Bool = true) {
        reminderTask?.cancel()
        removeBedtimeRequests(removeDelivered: removeDelivered)
    }

    private func removeBedtimeRequests(removeDelivered: Bool) {
        let ids = [bedtimeReminderID] + (0..<3).map { "\(bedtimeReminderID)-\($0)" }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        if removeDelivered { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }

    private func bedtimeRequests() -> [UNNotificationRequest] {
        let calendar = Calendar.current
        let now = Date()
        let alarmTotalMinutes = userData.alarmHour * 60 + userData.alarmMinute
        let wrappedMinutes = ((alarmTotalMinutes - (8 * 60 + 30)) % 1440 + 1440) % 1440
        guard var nextFire = calendar.date(bySettingHour: wrappedMinutes / 60, minute: wrappedMinutes % 60, second: 0, of: now) else { return [] }
        if nextFire <= now {
            nextFire = calendar.date(byAdding: .day, value: 1, to: nextFire) ?? nextFire
        }

        // まだ一度も移動時間を測っていなければ、目安の30分を使う
        let savedTravelSeconds = canUseCalendar ? UserDefaults.standard.integer(forKey: Self.lastTravelSecondsKey) : 0
        let travelMinutes = savedTravelSeconds > 0 ? max(1, savedTravelSeconds / 60) : 30
        let prepMinutes = userData.masterTasks.isEmpty
            ? 30
            : userData.masterTasks.map { Self.typicalDuration(for: $0) }.reduce(0, +)

        var requests: [UNNotificationRequest] = []
        for night in 0..<3 {
            guard let fireDate = calendar.date(byAdding: .day, value: night, to: nextFire) else { continue }
            let alarmDate = fireDate.addingTimeInterval(8.5 * 3600)
            let event = canUseCalendar ? calendarManager.firstTimedEvent(on: alarmDate, after: alarmDate, linked: userData.calendarLinked) : nil
            let plan = Self.bedtimePlan(
                alarmDate: alarmDate,
                event: event.map { (title: $0.title ?? "予定", start: $0.startDate, hasLocation: !($0.location ?? "").isEmpty) },
                travelMinutes: travelMinutes,
                prepMinutes: prepMinutes
            )
            let content = UNMutableNotificationContent()
            content.title = plan.title
            content.body = plan.body
            content.sound = .default
            let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            requests.append(UNNotificationRequest(identifier: "\(bedtimeReminderID)-\(night)", content: content, trigger: trigger))
        }

        return requests
    }

    static let lastTravelSecondsKey = "lastTravelSeconds"

    /// 夜の通知の文面。予定があれば出発時刻と準備時間、アラームが遅すぎれば前の晩のうちに知らせる
    static func bedtimePlan(alarmDate: Date,
                            event: (title: String, start: Date, hasLocation: Bool)?,
                            travelMinutes: Int,
                            prepMinutes: Int) -> (title: String, body: String) {
        let hhmm = AppState.hhmmFormatter
        let wake = hhmm.string(from: alarmDate)
        let sleepNote = "今から眠れば8時間半眠れます 🌙"
        guard let event else {
            return ("そろそろおやすみの時間", "明日は \(wake) 起床。\(sleepNote)")
        }
        let shortTitle = event.title.count > 12 ? String(event.title.prefix(12)) + "…" : event.title
        let departure = event.start.addingTimeInterval(event.hasLocation ? -Double(travelMinutes * 60) : 0)
        let readyMinutes = Int(departure.timeIntervalSince(alarmDate) / 60)
        let head = "明日 \(hhmm.string(from: event.start))「\(shortTitle)」"
        if readyMinutes < prepMinutes {
            let have = max(0, readyMinutes)
            return ("明日の作戦：準備の時間が足りないかも",
                    "\(head)。\(wake)起床だと、出発（\(hhmm.string(from: departure))ごろ）までの準備が\(have)分しかありません。アラームを早めませんか？")
        }
        let hours = readyMinutes / 60, minutes = readyMinutes % 60
        let readyText = hours == 0 ? "\(minutes)分" : (minutes == 0 ? "\(hours)時間" : "\(hours)時間\(minutes)分")
        if event.hasLocation {
            return ("明日の作戦",
                    "\(head)→ \(hhmm.string(from: departure))ごろ出発。\(wake)に起きれば準備に\(readyText)。\(sleepNote)")
        }
        return ("明日の作戦",
                "\(head)。\(wake)に起きれば、始まるまで\(readyText)。\(sleepNote)")
    }

    /// スケジュール済みの朝アラームをキャンセルする（同期）
    func cancelMorningAlarm() {
        morningAlarmTask?.cancel()
        // 鳴動中(alerting)の場合は stop、予約中の場合は cancel で確実に消す
        try? AlarmManager.shared.stop(id: Self.morningAlarmID)
        do {
            try AlarmManager.shared.cancel(id: Self.morningAlarmID)
        } catch {
            debugLog("⚠️ AlarmKit: アラームキャンセル失敗: \(error.localizedDescription)")
        }
    }
}
