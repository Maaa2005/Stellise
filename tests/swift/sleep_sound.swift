// Run via sleep_sound.py. Combine is real; there is no audio session or system timer.
import Combine
import Foundation

func check(_ ok: Bool, _ message: String) {
    if !ok { print("FAIL:", message); exit(1) }
}
func debugLog(_ message: String) {}
struct MediaStub {
    func url(forResource: String, withExtension: String) -> URL? { URL(fileURLWithPath: "/fixture") }
}
final class PlayerStub {
    init(contentsOf: URL) throws {}
    var numberOfLoops = 0, volume = 0.0
    func prepareToPlay() {}
    func play() {}
    func stop() {}
}
final class ManualTimer {
    static var current: ManualTimer?
    var tick: ((ManualTimer) -> Void)?
    static func scheduledTimer(withTimeInterval seconds: Double, repeats: Bool, block: @escaping (ManualTimer) -> Void) -> ManualTimer {
        check(seconds == 1 && repeats, "one-second timer")
        let timer = ManualTimer()
        timer.tick = block
        current = timer
        return timer
    }
    func fire() { tick?(self) }
    func invalidate() { tick = nil }
}

let appState = AppState()
let manager = appState.sleepSoundManager
let selectedTimerDuration: TimeInterval? = 61
// DISPLAY EXPRESSIONS
var dirty = true, parentChanges = 0
let child = changes.sink { dirty = true }
let parent = appState.objectWillChange.sink { parentChanges += 1 }
func render(_ time: String?, _ symbol: String) {
    check(dirty && parentChanges == 0, "only controls invalidated")
    dirty = false
    check(iconName() == symbol && countdown() == time, "expected \(symbol) \(time ?? "no countdown")")
}
render(nil, "play.fill")
tap(); render("1:01", "pause.fill")
let timer = ManualTimer.current!
timer.fire(); render("1:00", "pause.fill")
timer.fire(); render("0:59", "pause.fill")
for _ in 0..<58 { timer.fire() }
render("0:01", "pause.fill")
timer.fire(); render(nil, "play.fill")
timer.fire(); check(!dirty, "expired timer inactive")
tap(); render("1:01", "pause.fill")
tap(); render(nil, "play.fill")
manager.playSound(timerDuration: nil); render(nil, "pause.fill")
manager.prepareForAlarm(); render(nil, "play.fill")
print("OK: countdown, expiry, restart, manual and alarm stops, zero parent changes")
