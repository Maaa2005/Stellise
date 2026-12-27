"""Mac: python3 tests/swift/sleep_sound.py. Run the timer and display expressions without audio or a window."""
from pathlib import Path
import re
import subprocess

night = Path('Stellise/NightView.swift').read_text()
manager = Path('Stellise/SleepSoundManager.swift').read_text()
app = Path('Stellise/AppState.swift').read_text()
parent, _, controls = night.partition('private struct SleepSoundControls: View')
if re.search(r'@ObservedObject\s+var\s+\w+:\s*SleepSoundManager', parent):
    raise SystemExit('FAIL: timer updates must stay inside the sound controls')
if controls and ('SleepSoundControls(manager: appState.sleepSoundManager' not in parent
                 or 'sleepSoundManager.remainingTime' in parent):
    raise SystemExit('FAIL: player not confined to the Pro sound controls')

# Follow the view's actual observation source. Without a child @ObservedObject, only
# AppState can invalidate the view. Evaluate the real icon, countdown and button action.
view = controls or parent
observer = 'manager' if '@ObservedObject var manager: SleepSoundManager' in controls else 'appState'
icon = re.search(r'Image\(systemName: (.*?isPlaying .*?)\)', view)[1]
remaining, text = re.search(r'if let remaining = (\S+) \{\s*Text\((.*)\)', view).groups()
toggle = next(line for line in view.splitlines() if '.togglePlay(' in line)
start = view.index('private func formatRemaining(')
format_time = view[start:view.index('\n    }', start) + 6]
expressions = f'''
let changes = {observer}.objectWillChange
func tap() {{ {toggle} }}
func iconName() -> String {{ {icon} }}
func countdown() -> String? {{ if let remaining = {remaining} {{ return {text} }}; return nil }}
{format_time}
'''
manager = manager[manager.index('class SleepSoundManager:'):]
start = manager.index('private func activatePlaybackSession()')
manager = manager[:start] + 'private func activatePlaybackSession() {}' + manager[manager.index('\n    }', start) + 6:]
manager = manager.replace('Bundle.main', 'MediaStub()').replace('AVAudioPlayer', 'PlayerStub')
manager = manager.replace('timer: Timer?', 'timer: ManualTimer?').replace('Timer.scheduledTimer', 'ManualTimer.scheduledTimer')
if any(s in manager for s in ('AVAudio', 'Bundle.', ' Timer.', 'URLSession')):
    raise RuntimeError('Review unmocked boundary')
field = next(line for line in app.splitlines() if 'var sleepSoundManager =' in line)
fixture = Path(__file__).with_suffix('.swift').read_text().replace('// DISPLAY EXPRESSIONS', expressions)
program = '\n'.join([manager, 'final class AppState: ObservableObject {', field, '}', fixture])
sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
raise SystemExit(subprocess.run([
    'swiftc', '-frontend', '-interpret', '-sdk', sdk, '-swift-version', '5', '-default-isolation', 'MainActor', '-'
], input=program, text=True, timeout=60).returncode)
