#!/usr/bin/env python3
"""Real installed AppKit -> pinned Android companion pairing and native launch.

Requires an explicit coordinated handoff of emulator-5580/5582. Public AppKit
controls are driven through the test-only injected observer. Android actions use
visible UI nodes. Pairing QR/secret material stays only in a mode700 ignored QA
root, and never enters argv, stdout or committed evidence. No physical phone or
other emulator is touched. This runner is not a mock-transport acceptance test.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import time
import xml.etree.ElementTree as ET

REPO = Path(__file__).resolve().parents[1]
PACKAGE = 'com.sloopworks.droidally'
FIXTURE = 'com.sloopworks.droidally.companionfixture'

class InstalledFlow:
    def __init__(self, args):
        self.args = args
        self.root = args.qa_root.resolve(strict=True)
        mode = self.root.stat()
        assert stat.S_ISDIR(mode.st_mode) and mode.st_uid == os.getuid() and stat.S_IMODE(mode.st_mode) == 0o700
        self.output = args.output.resolve()
        self.output.mkdir(parents=True, exist_ok=False)
        self.sequence = 0
        self.events = []
        self.process = None
        self.launch_started_at = None
        self.root.mkdir(mode=0o700, exist_ok=True)
    def adb(self, *parts, binary=False, timeout=20):
        if parts[:2] == ('shell', 'input'):
            parts = ('shell', 'input', '-d', '0', *parts[2:])
        result = subprocess.run([str(self.args.adb), '-s', self.args.serial, *parts], check=True, capture_output=True, timeout=timeout)
        return result.stdout if binary else result.stdout.decode('utf-8', 'strict')
    def nodes(self):
        for attempt in range(3):
            try:
                self.adb('shell', 'uiautomator', 'dump', '--display-id', '0', '/sdcard/droidally-installed-flow.xml')
                break
            except subprocess.CalledProcessError as error:
                if error.returncode != 137 or attempt == 2:
                    raise
                time.sleep(.3)
        xml = self.adb('shell', 'cat', '/sdcard/droidally-installed-flow.xml')
        # The QR screen has an ImageView, not a textual secret. Still retain no
        # raw hierarchy: only exact matching nodes are consumed in memory.
        return list(ET.fromstring(xml).iter('node'))
    def phone_click(self, text, timeout=12, optional=False):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for n in self.nodes():
                if n.get('text', '').casefold() == text.casefold() and n.get('clickable') == 'true' and n.get('enabled') == 'true':
                    p = list(map(int, re.findall(r'\d+', n.get('bounds', ''))))
                    if len(p) == 4:
                        self.adb('shell', 'input', 'tap', str((p[0]+p[2])//2), str((p[1]+p[3])//2))
                        self.events.append({'kind': 'android_ui_action', 'action': text, 'monotonic': time.monotonic()})
                        return True
            if optional:
                return False
            time.sleep(.15)
        raise RuntimeError(f'Android UI action unavailable: {text}')
    def phone_choose_trusted_mac(self, name, trust_id, timeout=40):
        """Select this trust in the actual receiver dialog; retain no identifiers."""
        assert self.args.serial in ('emulator-5580', 'emulator-5582'), 'Exact QA emulator required'
        assert isinstance(name, str) and name and isinstance(trust_id, str) and re.fullmatch(r'[A-Fa-f0-9-]{36}', trust_id), 'Valid receiver identity required'
        labels = (name + ' · ' + trust_id[:6], name)
        deadline = time.monotonic() + timeout
        swipes = 0
        def bounds(node):
            match = re.fullmatch(r'\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]', node.get('bounds', ''))
            if not match:
                return None
            left, top, right, bottom = map(int, match.groups())
            return (left, top, right, bottom) if left >= 0 and top >= 0 and right > left and bottom > top else None
        while time.monotonic() < deadline:
            nodes = self.nodes()
            title = next((n for n in nodes if n.get('text') == 'Send to which Mac?'), None)
            if title is None:
                time.sleep(.15)
                continue
            parents = {child: parent for parent in nodes for child in parent}
            # The title and receiver list are siblings inside Android's dialog.
            # Use their smallest common container, never a background scroller.
            dialog = title
            lists = []
            while dialog in parents:
                dialog = parents[dialog]
                lists = [n for n in dialog.iter('node') if n.get('class', '').endswith(('.ListView', '.RecyclerView'))]
                if lists:
                    break
            if not lists:
                time.sleep(.15)
                continue
            receiver_nodes = [n for item in lists for n in item.iter('node')]
            for label in labels:  # Android adds the exact trust prefix only for duplicate names.
                for node in receiver_nodes:
                    if node.get('text') != label or node.get('clickable') != 'true' or node.get('enabled') != 'true':
                        continue
                    rect = bounds(node)
                    if rect is None:
                        continue
                    left, top, right, bottom = rect
                    x, y = (left + right)//2, (top + bottom)//2
                    list_bounds = [bounds(item) for item in lists if bounds(item)]
                    if not any(l <= x < r and t <= y < b for l, t, r, b in list_bounds):
                        continue
                    self.adb('shell', 'input', 'tap', str(x), str(y))
                    self.events.append({'kind': 'android_ui_action', 'action': 'Choose exact trusted Mac', 'receiver_disambiguated': label == labels[0], 'list_swipes': swipes, 'monotonic': time.monotonic()})
                    return True
            scroll = next((n for n in lists if n.get('scrollable') == 'true' and n.get('enabled') == 'true' and bounds(n)), None)
            if scroll is None or swipes >= 8:
                break
            left, top, right, bottom = bounds(scroll)
            x = (left + right)//2
            inset = max(1, (bottom - top)//5)
            start, end = bottom - inset, top + inset
            if start <= end:
                break
            self.adb('shell', 'input', 'swipe', str(x), str(start), str(x), str(end), '350')
            swipes += 1
            time.sleep(.2)
        raise RuntimeError('The exact trusted Mac was not available in the expected receiver dialog')
    def action(self, action, **fields):
        self.sequence += 1
        command = {'id': self.sequence, 'action': action, **fields}
        temporary = self.root / 'command-next.json'
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(descriptor, 'w') as stream:
            json.dump(command, stream)
        os.replace(temporary, self.root / 'command.json')
        start = time.monotonic()
        while time.monotonic() - start < 15:
            try:
                value = json.loads((self.root / 'receipt.json').read_text())
                if value['id'] == self.sequence:
                    self.events.append({'kind': 'appkit_action', 'action': action, 'ok': value['ok'], 'elapsed_ms': round((time.monotonic()-start)*1000, 2)})
                    assert value['ok'], f'AppKit action failed: {action}'
                    return value
            except (FileNotFoundError, json.JSONDecodeError):
                pass
            if self.process is not None and self.process.poll() is not None:
                raise RuntimeError('Installed Mac application exited during UI interaction')
            time.sleep(.05)
        raise RuntimeError(f'AppKit action did not return a receipt: {action}')
    def wait_text(self, text, timeout=35):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            value = self.action('status')
            if any(text in s for s in value['texts']):
                return value
            time.sleep(.15)
        raise RuntimeError(f'Mac state was not observed: {text}')
    def capture(self, name, window=None):
        self.action('capture', name=name, **({'window': window} if window else {}))
        data = (self.root / name).read_bytes()
        (self.output / name).write_bytes(data)
        return hashlib.sha256(data).hexdigest()
    def start(self):
        app = self.args.app.resolve(strict=True)
        executable = app / 'Contents/MacOS/DroidAlly'
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)], check=True, capture_output=True)
        helper = self.root / 'actions.dylib'
        subprocess.run(['clang', '-dynamiclib', '-fobjc-arc', '-framework', 'AppKit', str(REPO/'scripts/verify-companion-actions.m'), '-o', str(helper)], check=True, capture_output=True)
        environment = os.environ.copy()
        environment.update(DYLD_INSERT_LIBRARIES=str(helper), DROIDALLY_COMPANION_ACTIONS=str(self.root))
        for path in [self.root/'command.json', self.root/'receipt.json']:
            path.unlink(missing_ok=True)
        self.log = (self.root/'installed-host.log').open('wb')
        self.process = subprocess.Popen([str(executable), '--companion-qa-root', str(self.root), '--serial', self.args.serial] + (['--companion-launch-trace'] if self.args.trace else []), env=environment, stdout=self.log, stderr=subprocess.STDOUT)
        (self.root/'installed-host.pid').write_text(str(self.process.pid))
        self.events.append({'kind': 'installed_host_started', 'pid': self.process.pid, 'executable_sha256': hashlib.sha256(executable.read_bytes()).hexdigest(), 'qa_scope': True})
        self.action('status', window='DroidAlly')
        self.action('show_companion')
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            state = self.action('status')
            if any(b['label'] == 'Android device' and self.args.serial in b['title'] for b in state['buttons']):
                self.require_workspace(state)
                break
            time.sleep(.15)
        else:
            raise RuntimeError('The exact QA Android device did not appear in the workspace toolbar')
        self.action('select_adb', serial=self.args.serial)
        self.events.append({'kind': 'unified_toolbar_device_selected', 'serial': self.args.serial})
    def require_workspace(self, state):
        hosts = [w for w in state['windows'] if w.get('workspace_host')]
        assert len(hosts) == 1, 'Expected one unified workspace host'
        assert not any(w['title'] == 'DroidAlly Companion' for w in state['windows']), 'A separate Companion window was created'
        number = hosts[0]['number']
        if hasattr(self, 'workspace_window_number'):
            assert number == self.workspace_window_number, 'Navigation replaced the workspace host'
        self.workspace_window_number = number
        return hosts[0]
    def navigate(self, section):
        self.action('navigate', section=section)
        self.require_workspace(self.action('status'))
    def prepare_phone(self):
        apk = self.args.app.resolve(strict=True) / 'Contents/Resources/Companion/DroidAllyCompanion.apk'
        assert apk.is_file(), 'The installed candidate must bundle its Android companion APK'
        self.action('click', title='Install / Update Android Companion')
        self.wait_text('Android companion installed.', timeout=100)
        self.events.append({'kind': 'gui_companion_install_confirmed', 'bundled_apk_sha256': hashlib.sha256(apk.read_bytes()).hexdigest(), 'exact_selected_device': self.args.serial})
        self.action('click', title='Open Android Companion')
        # Explicit service consent/Android notification posting are independent.
        if self.phone_click('Start connection service', timeout=5, optional=True):
            self.phone_click('CONTINUE', optional=True)
            self.phone_click('Allow', optional=True)
    def reconnect(self):
        self.action('click', title='Connect Companion')
        self.wait_text('Authenticated companion connected', timeout=30)
        self.events.append({'kind': 'stored_pairing_reconnect', 'fresh_approval_required': False})
    def pair_by_import(self):
        self.phone_click('Pair a new Mac')
        qr = self.root/'pairing-frame.png'
        time.sleep(.5)  # Wait for Android's asynchronous QR image layout.
        qr.write_bytes(self.adb('exec-out', 'screencap', '-p', binary=True))
        os.chmod(qr, 0o600)
        try:
            self.action('click', title='Pair Companion…')
            if self.args.pairing_path == 'image':
                self.action('click', window='Pair Android Companion', title='Import QR Image…')
                self.action('choose_file', path=str(qr))
            else:
                # NSOpenPanel's remote UI cannot be selected reliably by the
                # public in-process observer. Exercise the real supported
                # manual-link path instead; neither link nor QR is evidence.
                reader = self.root/'read-private-qr.swift'
                reader.write_text('''import Foundation
import Vision
let request = VNDetectBarcodesRequest()
request.symbologies = [.qr]
try VNImageRequestHandler(url: URL(fileURLWithPath: CommandLine.arguments[1])).perform([request])
guard let link = request.results?.compactMap({ $0.payloadStringValue }).first(where: { $0.hasPrefix("droidally://pair?") }) else { exit(2) }
try Data(link.utf8).write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: .atomic)
''')
                private_link = self.root/'pairing-link.txt'
                try:
                    for attempt in range(4):
                        result = subprocess.run(['/usr/bin/swift', str(reader), str(qr), str(private_link)], capture_output=True, timeout=30)
                        if result.returncode == 0:
                            break
                        time.sleep(.3)
                        qr.write_bytes(self.adb('exec-out', 'screencap', '-p', binary=True))
                    else:
                        raise RuntimeError('The live Android pairing QR could not be decoded privately')
                    os.chmod(private_link, 0o600)
                    self.action('set_field', window='Pair Android Companion', label='Companion pairing link', value=private_link.read_text())
                    self.action('click', window='Pair Android Companion', title='Use Pairing Link')
                finally:
                    private_link.unlink(missing_ok=True)
                    reader.unlink(missing_ok=True)
            self.wait_text('Trust is pending phone approval', timeout=20)
            pending = self.action('status')
            mac_codes = set(re.findall(r'compare ([A-F0-9]{8})', '\n'.join(pending['texts'])))
            deadline = time.monotonic() + 15
            phone_code = None
            while time.monotonic() < deadline:
                text = '\n'.join(n.get('text', '') for n in self.nodes())
                matches = re.findall(r'\b([A-F0-9]{8})\b', text)
                phone_code = next((v for v in matches if v in mac_codes), None)
                if phone_code: break
                time.sleep(.2)
            assert mac_codes and phone_code, 'Phone and Mac did not show the same comparison code'
            self.events.append({'kind': 'comparison_code_matched', 'matched': True, 'code_retained': False})
            self.phone_click('Trust Mac')
            self.wait_text('Authenticated companion connected', timeout=30)
            self.events.append({'kind': 'actual_phone_approved_pairing', 'tls_pinned': True, 'pairing_path': self.args.pairing_path, 'camera_verified': False})
            self.capture('authenticated-companion-window.png')
        finally:
            qr.unlink(missing_ok=True)
        # Close the original expiring QR sheet only after credential acceptance.
        self.adb('shell', 'input', 'keyevent', '4')
    def launch_fixture(self):
        self.navigate('apps')
        self.wait_text('apps ready.', timeout=30)
        self.action('set_field', label='Search Android apps', value=FIXTURE)
        self.action('select_app', package=FIXTURE)
        self.capture('paired-catalog.png')
        start = time.monotonic()
        self.launch_started_at = time.time()
        self.action('click', title='Launch App')
        deadline = time.monotonic() + 35
        while time.monotonic() < deadline:
            for event_file in (self.root/'Logs').glob('session-*.log.jsonl'):
                if event_file.stat().st_mtime < self.launch_started_at:
                    continue
                # The wrapper may still be appending its last record.
                complete_rows = event_file.read_text().rsplit('\n', 1)[0]
                rows = [json.loads(line) for line in complete_rows.splitlines()]
                rows = [event for event in rows
                        if event.get('package') == FIXTURE and event.get('device') == self.args.serial
                        and event.get('backend') == 'native']
                presented = next((event['details'] for event in rows
                                  if event.get('event') == 'native_window_presented'
                                  and event['details'].get('visible') == 'true'), None)
                content = next((event['details'] for event in rows
                                if event.get('event') == 'native_content_presented'), None)
                if (presented and content and presented['window_number'] == content['window_number']
                        and int(presented['window_number']) > 0
                        and any(event.get('state') == 'running' for event in rows)):
                    break
            else:
                time.sleep(.2)
                continue
            break
        else:
            raise RuntimeError('The independent wrapper never presented decoded Android content')

        self.wrapper_pid = int(presented['pid'])
        assert self.process and self.wrapper_pid != self.process.pid, 'Expected independent window owner'
        assert presented['bundle_id'].startswith('com.sloopworks.droidally.launcher.')
        self.wrapper_executable = Path(subprocess.check_output(
            ['/bin/ps', '-p', str(self.wrapper_pid), '-o', 'comm='], text=True).strip()).resolve()
        assert self.wrapper_executable.is_relative_to(self.root/'Launchers.noindex')
        assert self.wrapper_executable.name == 'DroidAlly'
        (self.output/'native-session.log.jsonl').write_bytes(event_file.read_bytes())
        (self.output/'native-session.log').write_bytes(event_file.with_suffix('').read_bytes()[:262144])
        self.events.append({'kind': 'actual_native_android_window', 'package': FIXTURE,
                            'first_decoded_frame_confirmed': True, 'visible_window': True,
                            'independent_wrapper_pid': self.wrapper_pid,
                            'window_number': int(presented['window_number']),
                            'wrapper_bundle_id': presented['bundle_id'],
                            'visible_window_elapsed_ms': round((time.monotonic()-start)*1000, 2)})
        self.navigate('sessions')
        self.wait_text('Companion Verification', timeout=12)
        self.capture('registered-native-session.png')

    def close_fixture(self):
        self.action('click', title='Close App')
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            process = subprocess.run(['/bin/ps', '-p', str(self.wrapper_pid), '-o', 'comm='],
                                     text=True, capture_output=True)
            if process.returncode or Path(process.stdout.strip()).resolve() != self.wrapper_executable:
                self.events.append({'kind': 'wrapper_closed', 'pid': self.wrapper_pid})
                return
            time.sleep(.2)
        raise RuntimeError('The exact independent wrapper did not close')

    def finish(self, passed, error=None):
        value = {'passed': passed, 'scope': 'Installed Mac app + real Android companion TLS/GUI flow; isolated QA paths; signing acceptance separate', 'serial': self.args.serial, 'physical_focus_verified': False, 'events': self.events}
        if error: value['error'] = error
        (self.output/'results.json').write_text(json.dumps(value, indent=2))
        if self.process is not None and not self.args.leave_running:
            try: self.action('quit')
            except Exception: self.process.terminate()
            try: self.process.wait(timeout=35)
            except subprocess.TimeoutExpired: self.process.kill(); self.process.wait()
        if hasattr(self, 'log'): self.log.close()
        try: self.adb('shell', 'rm', '-f', '/sdcard/droidally-installed-flow.xml')
        except Exception: pass
    def hold(self):
        if not self.args.leave_running or self.process is None:
            return
        # Keep the exec session alive: its lifecycle otherwise reaps children.
        # External public-AppKit actions remain usable for subsequent checks.
        stop = self.root/'stop-installed-runner'
        stop.unlink(missing_ok=True)
        while self.process.poll() is None and not stop.exists():
            time.sleep(.25)
        if self.process.poll() is None:
            self.action('quit')
            self.process.wait(timeout=35)
        stop.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--serial', choices=['emulator-5580', 'emulator-5582'], required=True)
    parser.add_argument('--adb', type=Path, required=True)
    parser.add_argument('--qa-root', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--leave-running', action='store_true')
    parser.add_argument('--pairing-path', choices=['manual', 'image'], default='manual')
    parser.add_argument('--reuse-pairing', action='store_true')
    parser.add_argument('--trace', action='store_true', help='Record bounded QA-only startup and decoder metadata')
    parser.add_argument('--interactive', action='store_true', help='Prepare installed GUI, then retain it for real CUA actions; does not claim flow acceptance')
    args = parser.parse_args()
    flow = InstalledFlow(args)
    try:
        flow.start(); flow.prepare_phone()
        if args.interactive:
            assert args.leave_running, 'Interactive verification requires --leave-running'
            print('Installed GUI prepared for CUA; no acceptance claim. Waiting for exact owned app exit.', flush=True)
            flow.hold()
            flow.finish(False, 'Interactive session requires separately recorded actual flow evidence')
            return
        if args.reuse_pairing: flow.reconnect()
        else: flow.pair_by_import()
        flow.launch_fixture(); flow.close_fixture(); flow.finish(True)
        print('PASS: installed native pairing/catalog/session flow; see structured evidence', flush=True)
        flow.hold()
    except Exception as error:
        flow.finish(False, str(error))
        if args.leave_running:
            print('Installed flow stopped; the owned UI remains available for diagnosis', flush=True)
            flow.hold()
        raise

if __name__ == '__main__': main()
