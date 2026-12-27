"""Mac: python3 tests/swift/regressions.py. Run production paths with in-memory system boundaries only."""
from pathlib import Path
import re
import subprocess

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1] / 'Stellise'


def source(name):
    text = (APP / (name + '.swift')).read_text()
    return re.sub(r'^(?:@preconcurrency )?import .*$', '', text, flags=re.M)


def between(text, begin, end):
    a = text.index(begin)
    return text[a:text.index(end, a)]


def body(text, signature):
    """Extract methods in which braces balance (including comments and strings)."""
    a = text.index('    ' + signature)
    depth = 0
    for end in range(text.index('{', a), len(text)):
        depth += (text[end] == '{') - (text[end] == '}')
        if not depth:
            return text[a:end + 1]
    raise RuntimeError('Unbalanced method: ' + signature)


state = source('AppState')
# Replace only system boundaries. Keep the consent guards, save/load, alarm handling,
# scheduling, request construction and response handling of the version under test.
for signature, replacement in [
    ('private static func getSaveURL(', 'return URL(fileURLWithPath: "/memory")'),
    ('private func setupSensorLink()', ''),
    ('func configureAudioSession()', ''),
    ('private func playAlarmSound()', 'audioPlayer = AVAudioPlayer(); audioPlayer?.play()'),
]:
    method = body(state, signature)
    state = state.replace(method, method.split('{', 1)[0] + '{ ' + replacement + ' }')
for old, new in [
    ('try encoded.write(to: url, options: .atomic)', 'try Disk.write(encoded, url)'),
    ('try? Data(contentsOf: url)', 'Disk.read(url)'),
    ('try? FileManager.default.removeItem(at: url)', 'Disk.clear(url)'),
]:
    if state.count(old) != 1:
        raise RuntimeError('Review storage boundary: ' + old)
    state = state.replace(old, new)

scene = source('StelliseApp')
active = between(scene, '                if newPhase == .active {', '\n            }\n        }\n    }')
ringing = body(scene, 'private func handlePendingAlarmKitAlarm()')
launch = body(scene, 'func application(_ application:')
link = source('CalendarLinkView')
skip = link[:link.index('Text("今は連携しない")')].rsplit('Button {', 1)[1].split('} label:', 1)[0]
preview = between(source('FirstPlanPreviewView'), '        .task {', '\n        }\n        .interactiveDismissDisabled').split('{', 1)[1]
price = body(source('PremiumIntroView'), 'private func monthlyEquivalent(')
code = '\n'.join([
    source('DataModels'), source('WeatherResponse'), source('CalendarManager'), source('SnoozeGuardPlan'),
    source('SnoozeGuard').split('struct StopMorningAlarmIntent:')[0], state,
    '@MainActor final class Scene { let appState: AppState; let subscriptionManager = SubscriptionManager()',
    'init(_ state: AppState) { appState = state }; var currentHour = 0; func checkTimeAndSwitchTab() {}',
    'var isAgreed = true, isRequestingAccess = false, navigateNext = false, isGenerating = true',
    'func skipCalendar() {', skip, '}', 'func firstPreview() async {', preview, '}',
    'func activate() { let newPhase = Phase.active', active, '}', ringing, launch, '}', price,
])
if re.search(r'\b(import|FileManager|Bundle|Foundation\.URLSession|Foundation\.UserDefaults)\b|contentsOf:|\.write\(to:', code):
    raise RuntimeError('Review unmocked system boundary')

sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
program = '\n'.join([(HERE / 'SystemDoubles.swift').read_text(), code, (HERE / 'RegressionCases.swift').read_text()])
result = subprocess.run(['swiftc', '-frontend', '-interpret', '-sdk', sdk, '-swift-version', '5',
                         '-default-isolation', 'MainActor', '-enable-upcoming-feature',
                         'NonisolatedNonsendingByDefault', '-'], input=program, text=True, timeout=60)
raise SystemExit(result.returncode)
