"""Mac: python3 tests/swift/night_saves.py. Exercise save, Siri, foreground and reset in memory."""
from pathlib import Path
import subprocess


def read(name):
    return Path('Stellise', name + '.swift').read_text()


def part(source, start, stop):
    a = source.index(start)
    return source[a:source.index(stop, a)]


state, intents = read('AppState'), read('StelliseIntents')
intent = part(intents, 'struct CompleteTaskIntent:', 'struct StelliseShortcuts:')
perform = part(intent, 'func perform()', '\n}')
activate = part(read('StelliseApp'), 'if newPhase == .active {', 'currentHour = Calendar.current.component')
source = '\n'.join([
    part(state, 'struct TaskFeedback:', 'struct TaskSuggestionRequest:'),
    part(read('DataModels'), 'struct SleepReport:', 'var iconName: String'), '}',
    part(intents, 'struct SharedDataLoader:', 'struct ReadTasksIntent:'),
    'struct CompleteTaskIntent {', perform.replace('some IntentResult', 'IntentResult'), '}',
    'extension AppState {',
    part(state, 'private static func getSaveURL(', 'func deleteRemoteAccount('),
    part(state, 'func resetAllUserData()', 'private func setupSensorLink()'),
    'func activate() { let appState = self; let newPhase = Phase.active', activate, '}}',
    '}',
    Path(__file__).with_suffix('.swift').read_text().replace('// APP STATE METHODS', '\n'.join([
        part(state, '@Published var userData:', '// MARK: - UI状態管理'),
        part(state, 'private var nightSaveTask:', 'func startNextIncompleteTask('),
        part(state, 'func startNightSession()', 'func parseTime('),
    ])),
])
# Only replace device boundaries, not the encoder, disk snapshots, reset or task scheduling.
source = source.replace('FileManager.default', 'Disk.shared').replace('NSFileCoordinator', 'Coordinator')
source = source.replace('Data(contentsOf: url)', 'Disk.shared.read(url)')
source = source.replace('encoded.write(to: url, options: .atomic)', 'Disk.shared.write(encoded, url)')
source = source.replace('JSONEncoder().encode(data).write(to: url, options: .atomic)',
                        'Disk.shared.write(JSONEncoder().encode(data), url)')
source = source.replace('Task.sleep(for: .seconds(45))', 'Delay.sleep(for: .seconds(45))')
if any(s in source for s in ('FileManager', 'NSFileCoordinator', 'UserDefaults', 'contentsOf:', '.write(to:', 'URLSession')):
    raise RuntimeError('Review unmocked boundary')
sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
raise SystemExit(subprocess.run([
    'swiftc', '-frontend', '-interpret', '-sdk', sdk, '-swift-version', '5', '-default-isolation', 'MainActor',
    '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault', '-'
], input=source, text=True, timeout=60).returncode)
