"""Mac: python3 tests/swift/auth_requests.py. No Firebase, user defaults or network."""
from pathlib import Path
import subprocess

app = Path('Stellise/AppState.swift').read_text()
subscription = Path('Stellise/SubscriptionManager.swift').read_text()


def section(source, start, stop):
    a = source.index(start)
    return source[a:source.index(stop, a)]


# Use the actual request builders and all three AppState request/response paths.
# Stop the entitlement probe immediately after dispatch (before persisting any result).
api = section(subscription, 'enum StelliseAPI {', 'enum ProductID:')
sync = section(subscription, 'private func syncWithServer(', 'URLSession.shared.data(for: request)')
sync = sync[:sync.rindex('let (data, response)')] + '_ = try await URLSession.shared.data(for: request) } catch {} }'
source = '\n'.join([
    api,
    Path('Stellise/WeatherResponse.swift').read_text(),
    section(app, 'struct TaskFeedback:', 'struct StelliSeAlarmMetadata:'),
    'extension AppState {',
    section(app, 'private func updateTasksViaAI(', '// MARK: - フォールバック機能'),
    section(app, '// MARK: - API通信 (天気・交通)', '// MARK: - 保存・読み込み'),
    sync,
    '}',
]).replace('URLSession.shared', 'RequestSpy.shared')
if any(s in source for s in ('URLSession', 'UserDefaults', 'FirebaseAuth', 'FileManager')):
    raise RuntimeError('Review unmocked boundary')
fixture = Path(__file__).with_suffix('.swift').read_text()
sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
raise SystemExit(subprocess.run([
    'swiftc', '-frontend', '-interpret', '-sdk', sdk, '-swift-version', '5', '-default-isolation', 'MainActor',
    '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault', '-'
], input=source + '\n' + fixture, text=True, timeout=60).returncode)
