import Foundation

// 二度寝防止の時刻の計算を確かめる。実行: tests/swift/run.sh
var failures = 0
func check(_ ok: Bool, _ name: String) {
    print(ok ? "ok   \(name)" : "FAIL \(name)")
    if !ok { failures += 1 }
}
let t0 = Date(timeIntervalSince1970: 1_800_000_000)
func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
func plan(departure: Date? = nil) -> SnoozeGuardPlan {
    SnoozeGuardPlan(startedAt: t0, alarmKey: "06:45", departure: departure, needsMorningSetup: false)
}

check(plan().rings == [at(5), at(10), at(15), at(20), at(25)], "止めてから5分おきに5回")
check(plan(departure: at(12)).rings == [at(5), at(10)], "出発時刻より後は予約しない")
check(plan(departure: at(10)).rings == [at(5), at(10)], "出発時刻ちょうどは残す")
check(plan(departure: at(3)).rings.isEmpty && !plan(departure: at(3)).isActive(at: at(1)), "すぐ出発なら始めない")
check(plan(departure: at(-300)).rings.count == 5, "昼寝など、過ぎた出発時刻は使わない")

var p = plan()
check(p.isActive(at: at(0)) && p.isActive(at: at(39)) && !p.isActive(at: at(40)), "最後の1回から15分で自然に終わる")
check(p.nextRing(after: at(5)) == at(10), "鳴った直後の次は5分後")
check(p.nextRing(after: at(26)) == nil, "5回鳴ったら次はない")
p.trim(after: at(11))
check(p.rings == [at(5), at(10)], "あとから出発時刻が早まっても減らせる")

p = plan()
check(!SnoozeGuardPlan.shouldStart(current: p, alarmKey: "06:45", now: at(5)), "二度寝防止の分を止めても数え直さない")
check(!SnoozeGuardPlan.shouldStart(current: p, alarmKey: "07:00", now: at(5)), "動いている間は時刻が変わっても数え直さない")
p.finish(at: at(2))
check(!p.isActive(at: at(3)) && p.nextRing(after: at(3)) == nil, "確認できたら鳴らない")
check(!SnoozeGuardPlan.shouldStart(current: p, alarmKey: "06:45", now: at(30)), "早起きの確認後、設定時刻の本アラームでは始めない")
check(SnoozeGuardPlan.shouldStart(current: p, alarmKey: "08:00", now: at(30)), "別の時刻に掛け直したら始める")
check(SnoozeGuardPlan.shouldStart(current: p, alarmKey: "06:45", now: at(24 * 60)), "次の日は始める")
check(SnoozeGuardPlan.shouldStart(current: nil, alarmKey: "06:45", now: t0), "初めてなら始める")
let restored = try JSONDecoder().decode(SnoozeGuardPlan.self, from: JSONEncoder().encode(p))
check(restored == p, "アプリが終了しても、保存から元に戻る")

exit(failures == 0 ? 0 : 1)
