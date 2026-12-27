"""python3 tests/swift/scene_pause.py — run the real make/update methods without a GPU."""
from pathlib import Path
import subprocess

source = Path('Stellise/Background3D.swift').read_text()
start = source.index('private struct CelestialSceneView:')
view = source[start:source.index('\n}', start) + 2]
program = r'''
import Foundation

enum WeatherCondition { case clear, rain, snow, night }
protocol UIViewRepresentable {
    associatedtype Coordinator
    typealias Context = ViewContext<Coordinator>
}
struct ViewContext<C> { let coordinator: C }
enum Setting { case clear, multisampling2X, easeInEaseOut }
final class SCNAction {
    var timingMode = Setting.easeInEaseOut
    static func move(to: Double, duration: Double) -> SCNAction { SCNAction() }
}
final class SCNNode {
    var moves = 0
    func runAction(_ action: SCNAction) { moves += 1 }
}
final class Scene {
    var isPaused = false
    let body = SCNNode()
}
final class SCNView {
    var scene: Scene?
    var isPlaying = false
    var backgroundColor = Setting.clear
    var allowsCameraControl = false, autoenablesDefaultLighting = false, isUserInteractionEnabled = false
    var antialiasingMode = Setting.multisampling2X
    var rendersContinuously = false, preferredFramesPerSecond = 0
}
enum SceneBuilder {
    static func makeScene(for condition: WeatherCondition, hour: Double) -> (scene: Scene, body: SCNNode) {
        let scene = Scene()
        return (scene, scene.body)
    }
    static func celestialPosition(hour: Double, isNight: Bool) -> Double { hour }
}
''' + view + r'''
var failures = 0
func check(_ ok: Bool, _ message: String) {
    if !ok { print("FAIL:", message); failures += 1 }
}
for initial in [false, true] {
    let state = CelestialSceneView(condition: .night, hour: 0, isPaused: initial)
    let coordinator = state.makeCoordinator()
    let context = ViewContext(coordinator: coordinator)
    let view = state.makeUIView(context: context)
    func verify(_ condition: WeatherCondition, _ paused: Bool) {
        let label = "\(condition) paused=\(paused)"
        check(view.isPlaying == !paused && view.scene?.isPaused == paused, "renderer " + label)
        check(coordinator.isPaused == paused && coordinator.condition == condition, "state " + label)
        check(coordinator.body === view.scene?.body, "active object " + label)
    }
    func step(_ condition: WeatherCondition, _ paused: Bool) {
        let old = view.scene!
        let moves = old.body.moves
        let replace = coordinator.condition != condition
        CelestialSceneView(condition: condition, hour: 1, isPaused: paused).updateUIView(view, context: context)
        check((view.scene !== old) == replace, "replace only when weather changes")
        if paused { check(old.body.moves == moves && (!replace || view.scene!.body.moves == 0), "motion while paused") }
        if !paused && !replace { check(old.body.moves == moves + 1, "motion after resume") }
        verify(condition, paused)
    }
    verify(.night, initial)
    step(.night, false)
    step(.rain, true)       // change + hide in one update
    step(.rain, false)
    step(.rain, true)
    step(.snow, true)       // replace while hidden
    step(.snow, true)
    step(.clear, false)     // change + show in one update
    step(.clear, true)
    step(.night, false)
}
if failures != 0 { exit(1) }
print("OK: 2 initial states, 18 scene updates")
'''
raise SystemExit(subprocess.run(['swift', '-'], input=program, text=True, timeout=60).returncode)
