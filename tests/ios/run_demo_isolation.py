"""macOS: python3 tests/ios/run_demo_isolation.py. No simulator, account or network."""
from pathlib import Path
import subprocess


HERE = Path(__file__).resolve().parent


def source(read):
    # There is no iOS test target. Run the real entry points with host-side doubles,
    # omitting the view trees and unrelated iOS-only (audio, AlarmKit, etc.) methods.
    # Anchors are required: a moved/renamed entry point must fail the test, not skip it.
    def section(text, start, end=None):
        pos = text.index(start)
        return text[pos:text.index(end, pos) if end else None]

    state = read('AppState')
    app = read('StelliseApp')
    lifecycle = section(app, '.onChange(of: scenePhase)', '\n            }').split(' in\n', 1)[1]
    settings = read('SettingsView')
    open_delete = section(settings, 'Button(appState.isDeletingAccount ?', '\n                    }').split('{\n', 1)[1]
    deletion = section(settings, '    private func deleteAccount(for uid: String)', '\n}')
    parts = [
        read('AppClock'), read('DataModels'), read('WeatherResponse'), read('SubscriptionManager'),
        read('LocationManager'), read('CalendarManager'),
        section(app, 'class AppDelegate:', '@main'),
        section(read('StelliseIntents'), '@MainActor\nstruct SharedDataLoader', 'struct ReadTasksIntent'),
        section(read('SoundAnalyzer'), 'enum SoundGateMode:', 'private struct SoundGate {'),
        section(state, 'struct TaskFeedback:', '    static let hhmmFormatter'),
        section(state, '    func fetchTravelTime(', '    private func setupSensorLink()'),
        section(state, '    func cancelMorningAlarm()'),
        'extension Host {', deletion, '    func openDelete() {', open_delete, '    }',
        '    func pressDelete() { deleteAccount(for: "fixture") }',
        '    func transition(to newPhase: Phase) {', lifecycle, '    }', '}',
    ]
    # Only the doubles may import frameworks. In particular don't link StoreKit or Firebase.
    swift = '\n'.join(line for part in parts for line in part.splitlines()
                      if not line.startswith(('import ', '@preconcurrency import ')))
    return (HERE / 'DemoIsolation.swift').read_text() + '\n' + swift + '\nawait checkLaunch()\n'


def run(read):
    program = source(read)
    scenes = ['morning-rain', 'morning-clear', 'morning-done', 'night', 'sleep']
    cases = [(True, scene, ['-demo', scene]) for scene in scenes]
    cases += [
        (True, 'morning-clear', ['-demo']),
        (True, 'morning-clear', ['-demo', 'unknown']),
        (True, 'sleep', ['-existing', '-demo', 'sleep', '-demo', 'night']),
        (True, 'live', []),
        (True, 'live', ['night', '-existing']),
        (False, 'live', ['-demo', 'morning-rain']),
    ]
    for debug, expected, args in cases:
        flags = ['-D', 'DEBUG'] if debug else []
        subprocess.run(['swift', '-swift-version', '5', *flags, '-', expected, *args],
                       input=program, text=True, check=True, timeout=60)
    print(f'{len(cases)} launches passed (mock services only)')


if __name__ == '__main__':
    run(lambda name: (HERE.parents[1] / 'Stellise' / f'{name}.swift').read_text())
