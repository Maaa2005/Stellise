// Supported on both sides of the fix. The old model simply ignores the consent field.
var failed = 0
func check(_ ok: Bool, _ name: String) {
    print((ok ? "ok   " : "FAIL ") + name)
    if !ok { failed += 1 }
}
func settle() async {
    // All doubles return inline. Let unstructured main-actor lifecycle tasks run to completion.
    for _ in 0..<32 { await Task.yield() }
}
let center = UNUserNotificationCenter.current()
let alarms = AlarmManager.shared
let snooze = SnoozeGuard.shared
let ids = SnoozeGuard.alarmIDs
func app(linked: Bool = false, sleep: Bool = false) -> AppState {
    var fields: [String: Any] = ["hasConsented": true, "calendarLinked": linked, "travelMode": "driving"]
    if sleep { fields["sleepSessionStart"] = Date().addingTimeInterval(-7 * 3600).timeIntervalSinceReferenceDate }
    Disk.data = try! JSONSerialization.data(withJSONObject: fields)
    return AppState()
}
func revoke(_ state: AppState) {
    EKEventStore.permission = .denied
    state.reloadSharedUserData()
    EKEventStore.permission = .fullAccess
}
func resetSpies() {
    URLSession.sent = []; URLSession.beforeResponse = nil; Auth.onToken = nil
    EKEventStore.reads = 0; EKEventStore.location = nil; EKEventStore.permission = .fullAccess
    center.requests = [:]; center.prompts = 0; center.beforeAdd = nil; center.beforeAuthorization = nil
    EventTracker.shared.reset(); UserDefaults.standard.values = [:]
    alarms.rejected = []; alarms.ringing = []; alarms.booked = []; alarms.beforeSchedule = nil; snooze.reset()
}
extension SnoozeGuard {
    func seed(_ restored: SnoozeGuardPlan) { plan = restored }
}
extension AppState {
    var vibrationStopped: Bool { alarmEffectsTask?.isCancelled != false }
}

resetSpies()
let fresh = AppState()
Auth.loggedIn = false
_ = Scene(fresh).application(UIApplication(), didFinishLaunchingWithOptions: nil)
check(Auth.signIns == 0, "同意前の起動で匿名アカウントを作らない")
Auth.loggedIn = true
fresh.save()
check(Disk.data == nil, "設定途中を保存しても完了扱いにならない")
Disk.data = Data(#"{"masterTasks":["fixture-routine"],"calendarLinked":true}"#.utf8)
let legacy = AppState()
check(legacy.needsOnboarding && !legacy.userData.calendarLinked && legacy.userData.masterTasks == ["fixture-routine"], "同意の証拠がない旧設定はルーティンを保って同意を待つ")
Scene(legacy).activate()
await legacy.refreshSmartSchedule(isPremium: true)
await settle()
check(EventTracker.shared.events.isEmpty && EventTracker.shared.flushes == 0, "同意前の復帰で履歴を残さず送らない")
check(center.prompts == 0 && center.requests.isEmpty && EKEventStore.reads == 0 && URLSession.sent.isEmpty, "同意前は通知も予定取得も通信もしない")

resetSpies()
Disk.data = nil
let off = AppState()
let setup = Scene(off)
UserDefaults.standard.set(600, forKey: AppState.lastTravelSecondsKey)
setup.skipCalendar()
await off.finishOnboarding(didLinkCalendar: off.userData.calendarLinked)
check(setup.navigateNext && off.showFirstPlanPreview && !off.needsOnboarding && !AppState().needsOnboarding, "明示的な同意で初期設定が完了し、次の起動でも維持")
check(UserDefaults.standard.integer(forKey: AppState.lastTravelSecondsKey) == 0, "連携拒否で古い移動時間を消去")
await setup.firstPreview()
off.scheduleBedtimeReminder()
await settle()
let payload = try JSONSerialization.jsonObject(with: URLSession.sent.first!.httpBody!) as! [String: Any]
check((payload["calendar_events"] as? [Any])?.isEmpty == true && !off.dailyTasks.contains { $0.title == "出発" }, "連携なしの初回プレビューは予定を含めない")
check(center.requests.count == 3 && center.requests.values.allSatisfy { !$0.contains("fixture-") && $0.contains("起床。") }, "連携なしは予定を含まない通常通知だけ")
let departure = MyTask(title: "出発", time: "23:59", duration: "0 min", source: "system")
off.dailyTasks = [departure]
check(AppState.localDeparture(in: off.userData, calendar: off.calendarManager) == nil && EKEventStore.reads == 0, "OS許可が残っても保存済み出発・予定を使わない")

resetSpies()
let on = app(linked: true)
EKEventStore.location = "fixture-destination"
await on.refreshSmartSchedule(isPremium: true)
on.scheduleBedtimeReminder()
await settle()
check(URLSession.sent.contains { $0.url?.path == "/get_travel_time" } && URLSession.sent.contains { String(decoding: $0.httpBody ?? Data(), as: UTF8.self).contains("fixture-event") }, "連携ありだけ経路と予定を使う")
check(center.requests.count == 3 && center.requests.values.allSatisfy { $0.contains("fixture-even…") }, "連携ありの通知には予定が載る（12文字まで）")
on.recordFeedback(taskTitle: "fixture-task", isGood: true)
check(!on.userData.feedbackHistory.isEmpty && UserDefaults.standard.integer(forKey: AppState.lastTravelSecondsKey) == 900, "取り消し前には経路・評価が保存される")
revoke(on)
await settle()
check(!on.userData.calendarLinked && on.userData.feedbackHistory.isEmpty && on.dailyTasks.isEmpty && UserDefaults.standard.integer(forKey: AppState.lastTravelSecondsKey) == 0, "OS取り消しで旧経路・評価・段取りを破棄")
check(!center.requests.values.contains { $0.contains("fixture-") } && !AppState().userData.calendarLinked, "OS再許可だけでは連携や過去の通知を復活させない")

for location in [nil, "fixture-destination"] as [String?] {
    resetSpies()
    let state = app(linked: true)
    EKEventStore.location = location
    Auth.onToken = { Auth.onToken = nil; revoke(state) }
    await state.refreshSmartSchedule(isPremium: true)
    await settle()
    check(URLSession.sent.isEmpty && state.dailyTasks.isEmpty, "認証待ちに連携を取り消したら送らない: \(location == nil ? "AI" : "経路")")
    resetSpies()
    let late = app(linked: true)
    EKEventStore.location = location
    URLSession.beforeResponse = { URLSession.beforeResponse = nil; revoke(late) }
    await late.refreshSmartSchedule(isPremium: true)
    await settle()
    check(URLSession.sent.count == 1 && late.dailyTasks.isEmpty && late.lastAIGenerationDate == nil && UserDefaults.standard.integer(forKey: AppState.lastTravelSecondsKey) == 0, "取り消し後の応答を反映しない: \(location == nil ? "AI" : "経路")")
}
resetSpies()
let deleted = app(linked: true)
Auth.onToken = { Auth.onToken = nil; deleted.resetAllUserData() }
await deleted.refreshSmartSchedule(isPremium: true)
await settle()
check(URLSession.sent.isEmpty && Disk.data == nil && deleted.dailyTasks.isEmpty && EventTracker.shared.events.isEmpty, "認証中の削除で古い予定の送信・保存を再開しない")

for afterAdd in [false, true] {
    resetSpies()
    let state = app(linked: true)
    let cancel = { center.beforeAuthorization = nil; center.beforeAdd = nil; state.resetAllUserData() }
    if afterAdd { center.beforeAdd = cancel } else { center.beforeAuthorization = cancel }
    state.scheduleBedtimeReminder()
    await settle()
    check(center.requests.isEmpty && Disk.data == nil, "通知\(afterAdd ? "登録" : "許可")中の削除で過去の予約を残さない")
}

for (minutes, untilDeparture) in [(1, 3), (40, 60), (41, 60)] {
    resetSpies()
    let state = app(sleep: true)
    let stopped = Date().addingTimeInterval(-Double(minutes * 60))
    snooze.seed(SnoozeGuardPlan(startedAt: stopped, alarmKey: "06:45", departure: stopped.addingTimeInterval(Double(untilDeparture * 60)), needsMorningSetup: true))
    state.continueAfterLockScreenStop(isPremium: false)
    state.continueAfterLockScreenStop(isPremium: false)
    await settle()
    check(state.isAlarmFinished && state.userData.sleepReports.count == 1 && state.userData.sleepReports.first?.endDate == stopped && snooze.plan?.needsMorningSetup == false, "停止時刻で1回だけ集計: 出発まで\(untilDeparture)分・\(minutes)分後に復帰")
    check(URLSession.sent.count == 1 && !state.dailyTasks.isEmpty, "朝の準備も1回だけ: \(minutes)分後に復帰")
}
resetSpies()
let obsolete = app(sleep: true)
snooze.seed(SnoozeGuardPlan(startedAt: Date().addingTimeInterval(-86400), alarmKey: "06:45", departure: nil, needsMorningSetup: true))
obsolete.continueAfterLockScreenStop(isPremium: false)
await settle()
check(obsolete.sleepSessionStart != nil && URLSession.sent.isEmpty, "古い停止情報で新しい睡眠を終了しない")
resetSpies()
let lateRing = app(sleep: true)
let earlyStop = Date().addingTimeInterval(-46 * 60)
snooze.seed(SnoozeGuardPlan(startedAt: earlyStop, alarmKey: "06:45", departure: nil, needsMorningSetup: true))
alarms.ringing = [ids[4]]
Scene(lateRing).activate()
lateRing.stopAlarm(isPremium: false)
await settle()
check(snooze.plan?.startedAt == earlyStop && alarms.booked.isEmpty && lateRing.userData.sleepReports.first?.endDate == earlyStop, "遅れて止めた再鳴動で5件を再予約せず、最初の停止で集計")
resetSpies()
let ringing = app()
await snooze.begin(alarmKey: "06:45", departure: nil, fromLockScreen: false)
alarms.ringing = [ids[0]]
Scene(ringing).activate()
check(ringing.isAlarmRinging && AVAudioPlayer.playing, "再鳴動の音を開始")
ringing.finishSnoozeGuard()
check(!ringing.isAlarmRinging && ringing.vibrationStopped && !AVAudioPlayer.playing && alarms.booked.isEmpty, "歩数確認・解除でアプリの音、振動とOS予約を停止")
alarms.ringing = [AppState.morningAlarmID]
Scene(ringing).activate()
ringing.finishSnoozeGuard()
check(ringing.isAlarmRinging && AVAudioPlayer.playing, "確認完了で別の本アラームを止めない")
ringing.resetAllUserData()
await settle()

resetSpies()
alarms.rejected = [ids[0], ids[2], ids[4]]
await snooze.begin(alarmKey: "06:45", departure: nil, fromLockScreen: true)
let start = snooze.plan!.startedAt
let accepted = [start.addingTimeInterval(600), start.addingTimeInterval(1200)]
check(snooze.plan?.rings == accepted && snooze.plan?.nextRing(after: start) == accepted.first, "最初・中間・最後の予約失敗を予告しない")
let saved = try JSONDecoder().decode(SnoozeGuardPlan.self, from: UserDefaults.standard.data(forKey: "snoozeGuardPlan")!)
check(saved.rings == accepted, "確定した予約だけを復元")
snooze.trim(after: accepted[0])
check(alarms.booked == [ids[1]] && snooze.plan?.rings == [accepted[0]], "途中失敗後でも出発ちょうどの予約番号を維持")
resetSpies()
alarms.rejected = Set(ids)
await snooze.begin(alarmKey: "06:45", departure: nil, fromLockScreen: true)
check(!snooze.isActive && snooze.plan?.rings.isEmpty == true && snooze.plan?.needsMorningSetup == true, "全件失敗なら予告せず朝の準備は残す")
resetSpies()
alarms.beforeSchedule = {
    alarms.beforeSchedule = nil
    let first = snooze.plan!.startedAt.addingTimeInterval(300)
    snooze.trim(after: first)
}
await snooze.begin(alarmKey: "06:45", departure: nil, fromLockScreen: false)
check(alarms.booked == [ids[0]] && snooze.plan?.rings.count == 1, "予約中に出発が早まったら最初の1件だけを確定")
resetSpies()
alarms.beforeSchedule = { alarms.beforeSchedule = nil; snooze.finish() }
await snooze.begin(alarmKey: "06:45", departure: nil, fromLockScreen: false)
check(!snooze.isActive && alarms.booked.isEmpty, "予約中の解除が遅れた成功通知より優先される")

for (code, locale, annual, monthly) in [("USD", "en_US", "11.99", "1.00"), ("JPY", "ja_JP", "3000", "250"), ("KWD", "en_KW", "11.988", "0.999"), ("EUR", "de_DE", "14.88", "1.24")] {
    let format = Decimal.FormatStyle.Currency(code: code, locale: Locale(identifier: locale))
    let product = Product(price: Decimal(string: annual)!, priceFormatStyle: format)
    check(monthlyEquivalent(product) == Decimal(string: monthly)!.formatted(format), "月換算の桁数・記号: \(code)")
}
exit(failed == 0 ? 0 : 1)
