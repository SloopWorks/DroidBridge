#!/usr/bin/env python3
"""Test recovery of an outside-build app on the dedicated emulator-5580."""
import argparse
from dataclasses import dataclass, fields
import hashlib
import json
import os
import pathlib
import plistlib
import re
import shutil
import signal
import socket
import stat
import subprocess
import tempfile
import time


SERIAL = 'emulator-5580'
AVD = 'DroidBridge_API35'
FIXTURE_PACKAGE = re.compile(r'com\.sloopworks\.droidally\.testapp[0-9]{0,16}')
SCID = re.compile(r'[0-7][0-9a-f]{7}')
ADB_OVERRIDES = ('ADB_SERVER_SOCKET', 'ANDROID_ADB_SERVER_ADDRESS', 'ANDROID_ADB_SERVER_PORT', 'ADB_SERVER_PORT')
PROCESS_TOOL = '''import AppKit
import Darwin
let pid = Int32(CommandLine.arguments[2])!
if CommandLine.arguments[1] == "quit" {
    guard let app = NSRunningApplication(processIdentifier: pid), app.terminate() else { exit(1) }
} else {
    var info = proc_bsdinfo()
    let size = MemoryLayout<proc_bsdinfo>.stride
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size,
          info.pbi_uid == geteuid(), info.pbi_status != SZOMB else { exit(1) }
    var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { exit(1) }
    let executable = String(decoding: path.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
    print("\\(info.pbi_ppid) \\(info.pbi_start_tvsec) \\(info.pbi_start_tvusec) \\(executable)")
}
'''


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(args, timeout=15, check=True):
    return subprocess.run([str(arg) for arg in args], stdin=subprocess.DEVNULL, capture_output=True,
                          text=True, timeout=timeout, check=check)


def events(content):
    records = []
    for line in content.splitlines():
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue  # The raw log interleaves scrcpy output and may end mid-write.
        if isinstance(record, dict):
            records.append(record)
    return records


def read_events(path):
    return events(path.read_text(errors='replace')) if path.exists() else []


def wait(condition, message, host, timeout=50):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        require(host.poll() is None, f'Host exited while waiting for {message}.')
        value = condition()
        if value:
            return value
        time.sleep(.1)
    raise RuntimeError(f'Timed out waiting for {message}. Inspect the scoped host and session logs.')


def listener(port):
    result = run(['/usr/sbin/lsof', '-t', '-nP', f'-iTCP:{port}', '-sTCP:LISTEN'], timeout=4, check=False)
    pids = set(result.stdout.split())
    require(result.returncode == 0 and len(pids) == 1 and all(pid.isdecimal() for pid in pids),
            f'Expected one existing listener on local port {port}. Start the dedicated AVD and its ADB server first.')
    return int(pids.pop())


def server_version():
    def read(sock, count):
        result = bytearray()
        while len(result) < count:
            data = sock.recv(count - len(result))
            require(data, 'Shared ADB closed its version response early.')
            result.extend(data)
        return bytes(result)

    with socket.create_connection(('127.0.0.1', 5037), timeout=2) as sock:
        sock.sendall(b'000chost:version')
        require(read(sock, 4) == b'OKAY' and read(sock, 4) == b'0004', 'Cannot verify the existing shared ADB protocol.')
        return int(read(sock, 4), 16)


def process(tool, pid):
    result = run([tool, 'identity', pid], timeout=4, check=False)
    parts = result.stdout.strip().split(maxsplit=3)
    require(result.returncode == 0 and len(parts) == 4 and all(part.isdecimal() for part in parts[:3]),
            f'Process {pid} is absent or its exact same-user kernel identity cannot be read.')
    return int(parts[0]), (int(parts[1]), int(parts[2])), parts[3]


class Android:
    def __init__(self, executable, tool):
        self.executable = executable
        self.tool = tool
        self.listeners = self.listener_identities()
        adb_info, emulator_info = (identity for _, identity in self.listeners)
        require(pathlib.Path(adb_info[2]).name == 'adb', 'Port 5037 is not owned by ADB.')
        require(pathlib.Path(emulator_info[2]).name.startswith('qemu-system-') and '/emulator/' in emulator_info[2],
                'Port 5580 is not owned by the Android emulator.')
        installed = re.search(r'(?m)^Android Debug Bridge version 1\.0\.(\d+)$', run([executable, 'version']).stdout)
        require(installed and int(installed[1]) == server_version(),
                'Bundled ADB and the existing server use different protocols. Use an already-compatible shared server.')
        require(self('emu', 'avd', 'name').splitlines()[:1] == [AVD], f'Expected {AVD} at port 5580.')

    def listener_identities(self):
        pids = [listener(port) for port in (5037, 5580)]
        return tuple((pid, process(self.tool, pid)) for pid in pids)

    def __call__(self, *args):
        require(self.listener_identities() == self.listeners, 'The original ADB or dedicated AVD listener changed. Stop this run.')
        result = run([self.executable, '-s', SERIAL, *args]).stdout
        require(self.listener_identities() == self.listeners, 'The original ADB or dedicated AVD listener changed during the command.')
        return result


def display_activities(output):
    displays = {}
    current = None
    for line in output.splitlines():
        line = line.strip()
        if header := re.fullmatch(r'Display #([0-9]+)(?:\s.*)?', line):
            current = int(header[1])
            require(current not in displays, 'Duplicate display in Android activity output.')
            displays[current] = None
        elif current is not None and line.startswith('topResumedActivity='):
            require(displays[current] is None, 'Duplicate resumed activity on an Android display.')
            displays[current] = line
    require(displays.get(0), 'Display 0 has no readable foreground activity. Unlock the dedicated AVD and leave its current activity open.')
    return displays


def forwards(android):
    return frozenset(tuple(line.split()) for line in android('forward', '--list').splitlines()
                     if line.split()[:1] == [SERIAL])


def servers(android):
    return frozenset(tuple(line.split()) for line in android('shell', 'ps', '-A', '-o', 'PID,ARGS').splitlines()
                     if re.match(r'^\s*[1-9][0-9]*\s+\S*\bapp_process(?:32|64)?\s+.*\bcom\.genymobile\.scrcpy\.Server\s', line))


@dataclass(frozen=True)
class Resources:
    forwards: frozenset
    reverses: frozenset
    servers: frozenset
    scrcpy_displays: frozenset
    activities: frozenset

    @property
    def foreground(self):
        return dict(self.activities)[0]

    def differences(self, current):
        changes = {}
        for field in fields(self):
            original, observed = getattr(self, field.name), getattr(current, field.name)
            if original != observed:
                changes[field.name] = {'added': sorted(observed - original, key=repr),
                                       'missing': sorted(original - observed, key=repr)}
        return changes


def snapshot(android):
    output = android('shell', 'dumpsys', '-t', '3', 'display')
    display_rows = [line for line in output.splitlines() if line.lstrip().startswith('DisplayDeviceInfo{"scrcpy"')]
    scrcpy_displays = re.findall(r'DisplayDeviceInfo\{"scrcpy": uniqueId="([^"]+)"', '\n'.join(display_rows))
    require(len(set(scrcpy_displays)) == len(display_rows), 'Could not identify each scrcpy display uniquely.')
    activities = display_activities(android('shell', 'dumpsys', '-t', '3', 'activity', 'activities'))
    return Resources(forwards(android), frozenset(line.strip() for line in android('reverse', '--list').splitlines() if line.strip()),
                     servers(android), frozenset(scrcpy_displays), frozenset(activities.items()))


def preflight(android, package):
    require(android('get-state').strip() == 'device' and android('shell', 'getprop', 'sys.boot_completed').strip() == '1'
            and android('shell', 'getprop', 'ro.build.version.sdk').strip() == '35',
            f'Wait for {AVD} (API 35) to finish booting and become available as {SERIAL}.')
    require(android('shell', 'am', 'get-current-user').strip() == '0', 'Switch the dedicated AVD to Android user 0.')
    power = android('shell', 'dumpsys', '-t', '3', 'power')
    require(re.search(r'(?m)^\s*mWakefulness=Awake\s*$', power), 'Wake the dedicated AVD before starting the test.')
    activities = android('shell', 'dumpsys', '-t', '3', 'activity', 'activities')
    require(re.search(r'(?m)^\s*mKeyguardShowing=false\s*$', activities), 'Unlock the dedicated AVD before starting the test.')
    apk = android('shell', 'pm', 'path', '--user', '0', package).strip()
    require(re.fullmatch(r'package:/data/app/(?:[A-Za-z0-9_~+=-]+/)*' + re.escape(package)
                         + r'-[A-Za-z0-9_~+=-]+/base\.apk', apk),
            f'Install the disposable test app {package} for Android user 0 before starting the test.')
    require(f' {package}/' not in activities and f'packageName={package} ' not in activities,
            f'Close {package} on every display before starting the test.')


def named_event(rows, name):
    matches = [row for row in rows if row.get('event') == name]
    require(len(matches) <= 1, f'Expected at most one {name} receipt in the exact session.')
    return matches[0] if matches else None


def scoped_events(path, package, backend):
    rows = read_events(path)
    for row in rows:
        require((row.get('device'), row.get('package'), row.get('backend'), row.get('session'))
                == (SERIAL, package, backend, path.name.removeprefix('session-').removesuffix('.log.jsonl')),
                'A session event does not belong to the exact QA device, app, backend and session.')
    return rows


def running(logs, excluded, backend, package, android, baseline):
    candidates = []
    for path in logs.glob('session-*.log.jsonl'):
        if path.name in excluded:
            continue
        rows = scoped_events(path, package, backend)
        latest_state = next((row['state'] for row in reversed(rows) if 'state' in row), None)
        if latest_state != 'running':
            continue
        display = (named_event(rows, 'app_display_bound') or {}).get('display')
        if display is None:
            continue
        require(type(display) is int and display > 0 and display not in dict(baseline.activities),
                'The recovery fixture must be bound to its own new positive Android display.')
        if backend == 'native':
            if not named_event(rows, 'native_content_presented'):
                continue
        elif 'Texture' not in path.with_suffix('').read_text(errors='replace'):
            continue
        candidates.append((path, display))
    require(len(candidates) <= 1, 'More than one live display receipt matched the exact recovery phase.')
    if candidates:
        path, display = candidates[0]
        activities = display_activities(android('shell', 'dumpsys', '-t', '3', 'activity', 'activities'))
        require(activities[0] == baseline.foreground, 'Original display-0 foreground activity changed. Stop this run.')
        if f' u0 {package}/' in (activities.get(display) or ''):
            return path, display
    return None


def supervisor_receipt(rows, host_pid):
    receipt = named_event(rows, 'supervisor_started')
    require(receipt and type(receipt.get('parent')) is int and receipt['parent'] == host_pid,
            'The exact live host must own the unique supervisor start receipt.')
    require(not named_event(rows, 'supervisor_stopped'), 'The session supervisor has already stopped.')
    chain = [host_pid, receipt.get('child')]
    if 'guard' in receipt:
        chain.append(receipt['guard'])
    require(all(type(pid) is int and 1 < pid < 2**31 for pid in chain) and len(set(chain)) == len(chain),
            'The supervisor receipt contains invalid or repeated process IDs.')
    return chain[1], chain[2] if len(chain) == 3 else None


def supervisor_chain(rows, host, binary, supervisor, client, identify):
    child, guard = supervisor_receipt(rows, host.pid)
    require(host.poll() is None, 'The exact QA host has already exited.')
    host_info, child_info = (identify(pid) for pid in (host.pid, child))
    guard_info = identify(guard) if guard is not None else None
    public = guard_info[0] if guard_info else child_info[0]
    require(1 < public < 2**31 and public not in (host.pid, child, guard), 'Invalid public supervisor PID.')
    public_info = identify(public)
    require(host_info[2] == str(binary) and public_info[0] == host.pid and public_info[2] == str(supervisor)
            and child_info[2] == str(client) and (guard_info is None or
            (guard_info[2] == str(supervisor) and child_info[0] == guard)),
            'The live host, public supervisor, optional guard and bundled client do not match the session receipt.')
    return child, guard, public, host_info, public_info, guard_info, child_info


def native_target(path, package, root, host, identify, android, baseline):
    receipt = named_event(scoped_events(path, package, 'native'), 'native_resources') or {}
    scid, forward = receipt.get('scid'), receipt.get('forward')
    require(isinstance(scid, str) and SCID.fullmatch(scid) and int(scid, 16) > 0
            and isinstance(forward, str) and re.fullmatch(r'tcp:[1-9][0-9]{0,4}', forward) and int(forward[4:]) <= 65535,
            'The native session did not report a valid socket and forward.')
    owner = root / 'SessionReceipts' / f'{scid}.json'
    metadata = owner.lstat() if owner.exists() or owner.is_symlink() else None
    require(metadata and stat.S_ISREG(metadata.st_mode) and stat.S_IMODE(metadata.st_mode) == 0o600
            and metadata.st_uid == os.geteuid() and metadata.st_nlink == 1,
            'The native socket does not have an exact QA host ownership receipt.')
    receipt_owner = json.loads(owner.read_text())
    require(isinstance(receipt_owner, dict), 'The native session ownership receipt is invalid.')
    expected_owner = {'ownerPID': host.pid, 'serial': SERIAL, 'scid': scid}
    if 'ownerStart' in receipt_owner:
        _, (seconds, microseconds), _ = identify(host.pid)
        expected_owner['ownerStart'] = seconds * 1_000_000 + microseconds
    require(receipt_owner == expected_owner, 'The native socket does not have an exact QA host ownership receipt.')
    entry = (SERIAL, forward, f'localabstract:scrcpy_{scid}')
    require(entry in forwards(android) and entry not in baseline.forwards, 'The native forward is absent or predates this run.')
    matches = [row for row in servers(android) if {'com.genymobile.scrcpy.Server', '5.0.1', f'scid={scid}'} <= set(row)]
    require(len(matches) == 1 and matches[0] not in baseline.servers
            and matches[0][0] not in {row[0] for row in baseline.servers}, 'Expected exactly one new Android server for the owned socket.')
    pid = matches[0][0]
    identity = android('shell', 'cat', f'/proc/{pid}/stat').strip().rsplit(') ', 1)
    fields = identity[1].split() if len(identity) == 2 else []
    require(identity[0].startswith(f'{pid} (') and len(fields) > 19 and fields[19].isdecimal(),
            'Cannot identify the exact Android server start time.')
    return scid, pid, fields[19]


def disrupt(path, backend, host, root, package, app, identify, android, baseline):
    runtime = app / 'Contents/Resources/Runtime'
    client = runtime / ('bin/adb' if backend == 'native' else 'Player.app/Contents/MacOS/scrcpy')
    raw = path.with_suffix('')

    def current_chain():
        return supervisor_chain(read_events(raw), host, app / 'Contents/MacOS/DroidAlly',
                                runtime / 'bin/DroidAllySupervisor', client, identify)

    origin = current_chain()
    target = native_target(path, package, root, host, identify, android, baseline) if backend == 'native' else None
    if target:
        require(native_target(path, package, root, host, identify, android, baseline) == target,
                'The Android server identity changed before interruption.')
    require(current_chain() == origin and host.poll() is None, 'The supervised process identity changed before interruption.')
    child, guard, public = origin[:3]
    result = {'exact_supervised_client_pid': child, 'public_supervisor_pid': public, 'guard_pid': guard}
    if target:
        scid, pid, _ = target
        android('shell', 'kill', pid)
        return result | {'exact_scid': scid, 'android_pid': int(pid)}
    os.kill(child, signal.SIGKILL)
    return result


def require_transport_idle(baseline):
    require(not (baseline.forwards or baseline.reverses or baseline.servers or baseline.scrcpy_displays
                 or set(dict(baseline.activities)) != {0}),
            'Transport reconnect needs exclusive use of emulator-5580. End unrelated emulator sessions and forwards, or omit --exercise-transport-reconnect to test only exact-session recovery.')


def transport_reconnect(android, baseline, display, package):
    current = snapshot(android)
    activities = dict(current.activities)
    require(current.foreground == baseline.foreground and set(activities) == {0, display}
            and f' u0 {package}/' in (activities.get(display) or '')
            and len(current.scrcpy_displays) == len(current.servers) == 1,
            'Another activity, server or virtual display appeared before reconnect. Reconnect was skipped.')
    server, = current.servers
    socket_ids = [token[5:] for token in server if token.startswith('scid=') and SCID.fullmatch(token[5:])]
    require(len(socket_ids) == 1 and '5.0.1' in server, 'Cannot identify the sole pinned scrcpy socket before reconnect.')
    name = f'localabstract:scrcpy_{socket_ids[0]}'
    require(len(current.forwards) + len(current.reverses) == 1
            and all(name in row[2:] for row in current.forwards)
            and all(name in row.split()[1:] for row in current.reverses),
            'The emulator contains a missing or unrelated forward or reverse. Reconnect was skipped.')
    # ADB formats this as host-serial:emulator-5580:reconnect.
    return android('reconnect')


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2) + '\n')


def check_cleanup(android, baseline, out):
    start = time.monotonic()
    snapshots = []
    while True:
        changes = baseline.differences(snapshot(android))
        elapsed = round(time.monotonic() - start, 3)
        snapshots.append({'elapsed_seconds': elapsed, 'baseline_differences': changes})
        write_json(out, snapshots)
        if not changes:
            return
        if elapsed >= 10 or any(values['missing'] for values in changes.values()):
            raise RuntimeError(f'Emulator resources did not return to their baseline. Inspect {out}.')
        time.sleep(.2)


def cleanup_agent(root):
    suffix = hashlib.sha256(str(root).encode()).hexdigest()[:12]
    label = f'com.sloopworks.droidally.broker.qa.{suffix}'
    agent_paths = [root / 'LaunchAgents', pathlib.Path.home() / 'Library/LaunchAgents']
    plists = [directory / f'{label}.plist' for directory in agent_paths]
    present = [plist for plist in plists if plist.exists() or plist.is_symlink()]
    for plist in present:
        require(not plist.is_symlink(), f'Unexpected symlink at {plist}')
        data = plistlib.loads(plist.read_bytes())
        program, *arguments = data['ProgramArguments']
        require(data['Label'] == label and arguments == ['--companion-qa-root', str(root), '--serial', SERIAL]
                and pathlib.Path(program).parent.parent == root / 'CompanionBroker' / 'generations',
                f'Unexpected ownership for {plist}.')
    if present:
        run(['/bin/launchctl', 'bootout', f'gui/{os.getuid()}/{label}'], check=False)
        for plist in present:
            plist.unlink()


def exercise(app, out, temp, package, android, tool, backend, baseline, reconnect):
    root = temp / backend
    root.mkdir(mode=0o700)
    write_json(root / 'preferences.json', {'bulkWrapperOnboardingEnabled': False})
    write_json(root / 'audio-preferences.json', {'deviceAudioRoutes': {SERIAL: 'phone'}})
    logs = root / 'Logs'
    env = {key: value for key, value in os.environ.items() if not key.startswith(('DROIDALLY_', 'DYLD_'))}
    command = [str(app / 'Contents/MacOS/DroidAlly'), '--companion-qa-root', str(root), '--serial', SERIAL,
               '--launch', package, '--name', 'Recovery Acceptance', '--backend', backend]
    write_json(out / f'{backend}-command.json', command)

    def live(host, excluded, message):
        return wait(lambda: running(logs, excluded, backend, package, android, baseline), message, host)

    def event(path, name):
        return named_event(scoped_events(path, package, backend), name)

    with (out / f'{backend}-host.log').open('w') as log:
        host = subprocess.Popen(command, env=env, stdout=log, stderr=log)
        try:
            first, _ = live(host, set(), 'initial decoded content on the owned display')
            disruption = disrupt(first, backend, host, root, package, app, lambda pid: process(tool, pid), android, baseline)
            wait(lambda: event(first, 'recovery_enqueued'), 'transport failure queued without device absence', host)
            require(android('get-state').strip() == 'device', 'The dedicated emulator went offline during the exact-session exercise.')
            resumed, display = live(host, {first.name}, 'automatic successor decoded content')
            wait(lambda: event(resumed, 'recovery_succeeded'), 'the automatic successor recovery receipt', host)
            result = {'backend': backend, 'passed': True, 'host_pid': host.pid, 'same_host_survived': True,
                      'original': first.name, 'successor': resumed.name, 'decoded_content': True,
                      'disruption': disruption, 'transport_reconnect': 'not_requested'}
            if backend == 'native':
                original = event(first, 'native_content_presented')['details']['window_number']
                successor = event(resumed, 'native_content_presented')['details']['window_number']
                require(original == successor, 'Native recovery replaced the Mac window.')
                result['same_native_window'] = True
            if reconnect:
                previous = {path.name for path in logs.glob('session-*.log.jsonl')}
                start = time.monotonic()
                reconnect_output = transport_reconnect(android, baseline, display, package)
                restored, _ = live(host, previous, 'decoded content after the dedicated AVD reconnect')
                wait(lambda: event(restored, 'recovery_succeeded'), 'the transport recovery receipt', host)
                result.update(transport_successor=restored.name, scoped_adb_reconnect_output=reconnect_output.strip(),
                              transport_recovery_seconds=round(time.monotonic() - start, 3), transport_reconnect='passed')
            run([tool, 'quit', host.pid])
            require(host.wait(timeout=30) == 0, 'The exact QA host ended with a failure status.')
        finally:
            try:
                if host.poll() is None:
                    run([tool, 'quit', host.pid], check=False)
                    try:
                        host.wait(timeout=25)
                    except subprocess.TimeoutExpired:
                        host.kill()
                        host.wait(timeout=5)
            finally:
                for path in logs.glob('*'):
                    if path.is_file() and not path.is_symlink():
                        shutil.copy2(path, out / f'{backend}-{path.name}')
                try:
                    cleanup_agent(root)
                finally:
                    check_cleanup(android, baseline, out / f'{backend}-cleanup.json')
    print(f'PASS packaged {backend}: recovered from exact-session interruption with decoded content', flush=True)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=pathlib.Path)
    parser.add_argument('--output', type=pathlib.Path, required=True)
    parser.add_argument('--package', default='com.sloopworks.droidally.testapp7', help='An installed idle DroidAlly test fixture')
    parser.add_argument('--exercise-transport-reconnect', action='store_true',
                        help='Also reconnect all traffic on the dedicated AVD. Requires exclusive use of emulator-5580.')
    args = parser.parse_args()
    require(FIXTURE_PACKAGE.fullmatch(args.package), 'Choose a disposable com.sloopworks.droidally.testapp fixture package.')
    require(not any(key in os.environ for key in ADB_OVERRIDES), 'Unset ADB endpoint overrides before running this check.')
    app = args.app.resolve(strict=True)
    out = args.output.resolve()
    require('.build' not in app.parts and app.suffix == '.app', 'Use an installed .app copied outside .build.')
    out.mkdir(parents=True, exist_ok=True)
    require(not any(out.iterdir()), 'Choose an empty output directory for new recovery evidence.')
    executable = app / 'Contents/MacOS/DroidAlly'
    adb = app / 'Contents/Resources/Runtime/bin/adb'
    require(all(path.is_file() and not path.is_symlink() and os.access(path, os.X_OK) for path in (executable, adb)),
            'The outside-build app must directly contain its packaged host and ADB executables.')
    with tempfile.TemporaryDirectory(prefix='droidally-recovery-', dir='/private/tmp') as scope:
        temp = pathlib.Path(scope)
        source, tool = temp / 'process.swift', temp / 'process'
        source.write_text(PROCESS_TOOL)
        run(['/usr/bin/swiftc', source, '-o', tool], timeout=60)
        android = Android(adb, tool)
        preflight(android, args.package)
        baseline = snapshot(android)
        if args.exercise_transport_reconnect:
            require_transport_idle(baseline)
        write_json(out / 'baseline.json', {field.name: sorted(getattr(baseline, field.name), key=repr) for field in fields(baseline)})
        results = [exercise(app, out, temp, args.package, android, tool, backend, baseline, args.exercise_transport_reconnect)
                   for backend in ('native', 'scrcpy')]
    write_json(out / 'results.json', {'artifact': str(app), 'sha256': hashlib.sha256(executable.read_bytes()).hexdigest(),
                                      'serial': SERIAL, 'fixture_package': args.package, 'results': results})


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        raise SystemExit(f'Recovery acceptance stopped. {error}') from None
