#!/usr/bin/env python3
"""Measure the installed wrapper with a privately paired broker and owned Android target."""
import argparse
from contextlib import nullcontext
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
import re
import secrets
import socket
import stat
import subprocess
import tempfile
import time


TARGET = re.compile(r'com\.sloopworks\.droidally\.readinesspreview[a-z0-9]{1,48}')
OWNER = re.compile(r'topResumedActivity=ActivityRecord\{[0-9a-f]+ u0 com\.sloopworks\.droidally/(?:\.MainActivity|com\.sloopworks\.droidally\.MainActivity) t\d+\}')
SESSION = re.compile(r'session-[0-9A-Fa-f-]{36}\.log')
SCID = re.compile(r'[0-7][0-9a-f]{7}')
TITLE = 'Startup Performance Probe'
OBSERVER_MODES = ('injected', 'native', 'paired')
NATIVE_OBSERVER = 'native_appkit_v1'
NATIVE_TOKEN = re.compile(r'[0-9a-f]{32}')
ADB_ENDPOINT_OVERRIDES = ('ADB_SERVER_SOCKET', 'ANDROID_ADB_SERVER_ADDRESS', 'ANDROID_ADB_SERVER_PORT', 'ADB_SERVER_PORT')
# The packaged android-tools 37.0.0 source pins ADB_SERVER_VERSION to 41.
ADB_PROTOCOL_VERSION = 41


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def private_directory(path, exact_mode=True):
    metadata = path.lstat()
    mode = stat.S_IMODE(metadata.st_mode)
    require(path.is_absolute() and path.resolve(strict=True) == path and stat.S_ISDIR(metadata.st_mode)
            and metadata.st_uid == os.geteuid() and (mode == 0o700 if exact_mode else not mode & 0o022),
            f'Expected a safe canonical directory owned by this user: {path}')


def read_regular(path, limit, mode=None, *, allow_replaced=False):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        metadata = os.fstat(stream.fileno())
        require(stat.S_ISREG(metadata.st_mode) and metadata.st_uid == os.geteuid()
                and (mode is None or stat.S_IMODE(metadata.st_mode) == mode),
                f'Unsafe benchmark file ownership or permissions: {path.name}')
        if allow_replaced and metadata.st_nlink == 0:
            # An atomic update can unlink the opened inode before fstat.
            return None
        require(metadata.st_nlink == 1,
                f'Unsafe benchmark file ownership or permissions: {path.name}')
        data = stream.read(limit + 1)
        require(len(data) <= limit, f'Benchmark file exceeds the read bound: {path.name}')
    return data


def target_receipt(root, path, package, serial):
    require(TARGET.fullmatch(package), 'Choose an exact disposable com.sloopworks.droidally.readinesspreview<suffix> package')
    require(path.parent == root and path.name == 'preview-target.json',
            '--target-receipt must be preview-target.json directly inside the QA root')
    receipt = json.loads(read_regular(path, 4096, 0o600))
    require(isinstance(receipt, dict) and type(receipt.get('schema')) is int and receipt['schema'] == 1
            and receipt.get('serial') == serial and receipt.get('package') == package,
            'The install receipt does not identify the requested emulator and disposable package')
    apk = receipt.get('installed_apk', '')
    owner = receipt.get('owner_display0', '')
    require(isinstance(apk, str) and re.fullmatch(r'/data/app/(?:[A-Za-z0-9_~+=-]+/)*'
            + re.escape(package) + r'-[A-Za-z0-9_~+=-]+/base\.apk', apk),
            'Expected the exact installed APK path for the disposable package')
    require(isinstance(owner, str) and OWNER.fullmatch(owner), 'The receipt needs the original display-0 companion task')
    return receipt


def executable(path):
    path = path.resolve(strict=True)
    require(path.is_file() and os.access(path, os.X_OK), f'Expected an executable file: {path}')
    return str(path)


def verify_observable_app(app, mode='injected'):
    """Check the exact signed executable and the observer advertised by its bundle."""
    require(mode in OBSERVER_MODES, 'Unknown observer mode')
    app = app.resolve(strict=True)
    executable_path = app/'Contents/MacOS/DroidAlly'
    wrapper = executable(executable_path)
    if mode != 'native':
        identity = subprocess.run(['/usr/bin/codesign', '-d', '--verbose=4', wrapper],
                                  check=True, capture_output=True, text=True, timeout=15)
        flags = re.search(r'(?m)^CodeDirectory .*? flags=0x([0-9a-fA-F]+)\b', identity.stderr)
        require(flags is not None, 'Cannot determine the startup observer policy of the signed executable')
        require(not int(flags[1], 16) & 0x10000,
                'The injected observer requires a non-hardened local QA app. Use --observer native for a hardened app.')
        if mode == 'paired':
            require(int(flags[1], 16) & 0x2, 'Paired observer calibration requires a local ad-hoc signature')
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)],
                   check=True, capture_output=True, timeout=30)
    info_path = app/'Contents/Info.plist'
    require(info_path.resolve(strict=True) == info_path and wrapper == str(executable_path),
            'The bundle must directly contain its signed Info.plist and DroidAlly executable')
    with info_path.open('rb') as stream:
        info = plistlib.load(stream)
    require(isinstance(info, dict) and info.get('CFBundleExecutable') == executable_path.name,
            'The verified bundle does not identify the DroidAlly executable')
    version = info.get('DroidAllyStartupObserverVersion')
    native_v1 = type(version) is int and version == 1
    require(mode == 'injected' or native_v1, 'Expected sealed DroidAllyStartupObserverVersion integer 1')
    return wrapper, native_v1


def process_identity(pid):
    result = subprocess.run(['/bin/ps', '-ww', '-p', str(pid), '-o', 'lstart=,command='],
                            capture_output=True, text=True, timeout=3)
    require(result.returncode in (0, 1), 'Cannot inspect an owned benchmark process identity')
    return result.stdout.strip()


def child_processes(pid):
    result = subprocess.run(['/usr/bin/pgrep', '-P', str(pid)], capture_output=True, text=True, timeout=3)
    require(result.returncode in (0, 1), 'Cannot inspect the exact benchmark child process tree')
    return [int(value) for value in result.stdout.split()]


def adb_listener():
    result = subprocess.run(['/usr/sbin/lsof', '-t', '-nP', '-iTCP:5037', '-sTCP:LISTEN'],
                            capture_output=True, text=True, timeout=3)
    pids = set(result.stdout.split())
    require(result.returncode == 0 and len(pids) == 1 and all(pid.isdecimal() for pid in pids),
            'The existing shared ADB listener on localhost:5037 must be available')
    pid = pids.pop()
    identity = process_identity(pid)
    require(identity, 'Cannot verify the current ADB listener identity')
    return pid, identity


def adb_server_protocol():
    def read_exact(connection, count):
        data = bytearray()
        while len(data) < count:
            chunk = connection.recv(count - len(data))
            require(chunk, 'The existing shared ADB listener closed its version response early.')
            data.extend(chunk)
        return bytes(data)

    try:
        with socket.create_connection(('127.0.0.1', 5037), timeout=2) as connection:
            # A host-only request on the existing socket cannot start ADB, kill
            # the server, or select an Android transport.
            connection.sendall(b'000chost:version')
            require(read_exact(connection, 4) == b'OKAY' and read_exact(connection, 4) == b'0004',
                    'The existing shared ADB listener did not supply a protocol version.')
            version = read_exact(connection, 4)
            require(re.fullmatch(rb'[0-9a-fA-F]{4}', version), 'The shared ADB protocol response is invalid.')
            return int(version, 16)
    except OSError as error:
        raise RuntimeError('Cannot query the existing shared ADB protocol on localhost:5037.') from error


def verify_adb_server(adb, environment):
    listener = adb_listener()
    version = adb_server_protocol()
    require(adb_listener() == listener, 'The shared ADB listener changed during the protocol check.')
    require(version == ADB_PROTOCOL_VERSION,
            f'Shared ADB protocol {version} differs from the packaged protocol {ADB_PROTOCOL_VERSION}. '
            'Use an already-running compatible ADB server before benchmarking.')
    # `adb version` is a local command. Corroborate the pinned protocol in
    # this particular bundle before permitting any server or device command.
    local = subprocess.run([adb, 'version'], env=environment, text=True, check=True,
                           capture_output=True, timeout=5).stdout
    versions = re.findall(r'(?m)^Android Debug Bridge version 1\.0\.(\d+)\r?$', local)
    require(len(versions) == 1 and int(versions[0]) == version,
            'The selected ADB client does not match the existing server protocol. Use the verified packaged runtime.')
    require(adb_listener() == listener, 'The shared ADB listener changed during client preflight.')
    return listener


def adb_on_existing_server(command, environment, listener, *, timeout=5, check=True, text=True):
    require(adb_listener() == listener, 'The shared ADB listener changed before the Android command.')
    result = subprocess.run(command, env=environment, text=text, check=check, capture_output=True, timeout=timeout)
    require(adb_listener() == listener, 'The shared ADB listener changed during the Android command.')
    return result


def display_activities(output):
    displays = {}
    current = None
    for line in output.splitlines():
        line = line.strip()
        header = re.fullmatch(r'Display #([0-9]+)(?:\s.*)?', line)
        if header:
            current = int(header[1])
            require(current not in displays, 'Duplicate display in the Android activity snapshot')
            displays[current] = None
        elif current is not None and line.startswith('topResumedActivity='):
            require(displays[current] is None, 'Duplicate resumed activity on an Android display')
            displays[current] = line
    return displays


class AndroidGuard:
    def __init__(self, adb, serial, receipt, environment):
        self.adb, self.serial, self.receipt, self.environment = adb, serial, receipt, environment
        self.listener = verify_adb_server(self.adb, self.environment)
        require(self.read('emu', 'avd', 'name').splitlines()[:1] == ['DroidBridge_API35'], 'Expected the dedicated DroidBridge_API35 AVD')
        require(self.read('shell', 'am', 'get-current-user').strip() == '0', 'Expected Android user 0')
        self.baseline = self.displays()
        self.idle()

    def read(self, *command, global_command=False, timeout=5):
        prefix = [self.adb] if global_command else [self.adb, '-s', self.serial]
        return adb_on_existing_server(prefix + list(command), self.environment, self.listener, timeout=timeout).stdout

    def displays(self):
        activities = display_activities(self.read('shell', 'dumpsys', '-t', '3', 'activity', 'activities'))
        require(activities.get(0) == self.receipt['owner_display0'], 'Original display-0 task changed')
        return activities

    def target_displays(self, activities):
        component = f' {self.receipt["package"]}/'
        return [display for display, activity in activities.items() if activity and component in activity]

    def idle(self, draining_display=None):
        require(adb_listener() == self.listener, 'The shared ADB listener changed')
        actual = self.read('shell', 'pm', 'path', '--user', '0', self.receipt['package']).splitlines()
        require(actual == [f'package:{self.receipt["installed_apk"]}'], 'Installed disposable APK does not match the receipt')
        activities = self.displays()
        stable = {display: activity for display, activity in activities.items() if display != draining_display}
        require(stable == self.baseline and not self.target_displays(stable),
                'Android displays must return to their baseline and the disposable package must be idle')
        return draining_display not in activities

    def owns_forward(self, forward, scid, timeout=5):
        exact = [self.serial, forward, f'localabstract:scrcpy_{scid}']
        return any(line.split() == exact for line in self.read('forward', '--list', global_command=True, timeout=timeout).splitlines())


def session_logs(root):
    logs = root/'Logs'
    if not os.path.lexists(logs):
        return set()
    private_directory(logs, exact_mode=False)
    return {path for path in logs.iterdir() if SESSION.fullmatch(path.name)}


def parse_log(data):
    events = []
    for line in data.splitlines():
        if line.startswith(b'{'):
            try:
                value = json.loads(line)
            except (UnicodeDecodeError, json.JSONDecodeError):
                continue
            if isinstance(value, dict):
                events.append(value)
    return events


def matching_sessions(paths, pid):
    matching = {}
    for path in paths:
        events = parse_log(read_regular(path, 1_048_576))
        if any(event.get('event') == 'supervisor_started' and event.get('parent') == pid for event in events):
            matching[path] = events
    return matching


def event_log(path):
    return path.with_suffix('.log.jsonl')


def wait_for_video(path, child, began, token=None, retained=None):
    deadline = began + 25
    native = token is not None
    initial = None
    while time.monotonic() < deadline:
        raw = read_regular(path, 4096, 0o600 if native else None, allow_replaced=True) if os.path.lexists(path) else None
        if raw is not None:
            value = json.loads(raw)
            require(isinstance(value, dict) and value.get('pid') == child.pid,
                    'Window observation belongs to a different process')
            video = value.get('first_presented_video_uptime')
            if native:
                require(NATIVE_TOKEN.fullmatch(token) and type(value.get('schema')) is int and value['schema'] == 1
                        and value.get('observer') == NATIVE_OBSERVER and value.get('token') == token
                        and type(value['pid']) is int and type(value.get('window_number')) is int
                        and value['window_number'] > 0, 'Native window observation has an invalid schema, token or window')
                constructor, preview = value.get('constructor_uptime'), value.get('first_visible_window_uptime')
                require(all(type(uptime) in (float, int) for uptime in (constructor, preview))
                        and 'first_presented_video_uptime' in value
                        and (video is None or type(video) in (float, int)),
                        'Native window observation must record its uptime phases')
                require(began <= constructor <= preview <= time.monotonic() and constructor - began < 5,
                        'Observer and parent clocks do not agree')
                phases = (constructor, preview, value['window_number'])
                require(initial is None or phases == initial, 'Native window observation changed its initial window or timing')
                initial = phases
            if video is not None:
                constructor = value['constructor_uptime']
                preview = value['first_visible_window_uptime']
                require(began <= constructor <= preview <= video <= time.monotonic() and constructor - began < 5,
                        'Observer and parent clocks do not agree')
                if retained is not None:
                    with retained.open('xb') as copy:
                        copy.write(raw)
                return {'local_preview_ms': (preview - began) * 1000,
                        'first_presented_video_ms': (video - began) * 1000,
                        'first_presented_video_uptime': video,
                        'constructor_to_preview_ms': (preview - constructor) * 1000,
                        'spawn_uptime': began, 'wrapper_pid': child.pid, 'window_number': value['window_number']}
        require(child.poll() is None, 'The exact wrapper sample exited before presenting video')
        time.sleep(.01)
    raise RuntimeError('The exact wrapper sample did not present video within 25 seconds')


def verify_content(android, root, child, prior_logs, row, native_v1=False):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        matching = matching_sessions(session_logs(root) - prior_logs, child.pid)
        require(len(matching) <= 1, 'More than one supervisor session matched the exact wrapper')
        for path in matching:
            data = read_regular(event_log(path), 1_048_576)
            events = [event for event in parse_log(data) if event.get('package') == android.receipt['package']
                      and event.get('device') == android.serial and event.get('backend') == 'native']
            by_name = {event['event']: event for event in events if 'event' in event}
            resources = by_name.get('native_resources', {})
            display = by_name.get('app_display_bound', {}).get('display')
            if not ('native_content_presented' in by_name and display):
                continue
            presented = by_name['native_content_presented']['details']
            require(presented['window_number'] == str(row['window_number']),
                    'The native content receipt belongs to a different window')
            if native_v1:
                uptime = presented.get('uptime')
                require(isinstance(uptime, str) and re.fullmatch(r'[0-9]+(?:\.[0-9]+)?', uptime),
                        'The native content receipt is missing its presentation uptime')
                content_uptime = float(uptime)
                earliest_video = min(row['first_presented_video_uptime'],
                                     row.get('native_observation', row)['first_presented_video_uptime'])
                require(row['spawn_uptime'] <= content_uptime <= earliest_video,
                        'The native content event is outside the sample observation interval')
                metrics = presented
            else:
                if 'qa_video_metrics' not in by_name:
                    continue
                metrics = by_name['qa_video_metrics']['details']
            frames = metrics.get('frames')
            require(metrics.get('config_fps') == '30' and isinstance(frames, str)
                    and re.fullmatch(r'[0-9]+', frames) and int(frames) > 0,
                    'Expected decoded video with the Balanced 30 fps descriptor')
            require(type(display) is int and display > 0 and display not in android.baseline,
                    'The native wrapper did not allocate a new positive display')
            scid, forward = resources.get('scid', ''), resources.get('forward', '')
            require(SCID.fullmatch(scid) and re.fullmatch(r'tcp:[1-9][0-9]{0,4}', forward)
                    and int(forward[4:]) <= 65535, 'The exact native session did not report valid owned resources')
            receipts = root/'SessionReceipts'
            private_directory(receipts)
            session = json.loads(read_regular(receipts/f'{scid}.json', 4096, 0o600))
            require(isinstance(session, dict), 'The native session ownership receipt is invalid')
            if 'ownerStart' in session:
                owner_start = session.pop('ownerStart')
                require(type(owner_start) is int and owner_start > 0,
                        'The native session receipt contains an invalid process start identity')
            require(session == {'ownerPID': child.pid, 'serial': android.serial, 'scid': scid},
                    'The native session receipt does not identify the exact wrapper and socket')
            require(android.owns_forward(forward, scid), 'The exact native video forward was not active')
            active = android.displays()
            if android.target_displays(active) == [display]:
                require({key: value for key, value in active.items() if key != display} == android.baseline,
                        'Android activity on another display changed during the sample')
                row.update({'display': display, 'config_fps': 30, 'scid': scid, 'owned_forward': forward,
                            'android_content_presented': True})
                if native_v1:
                    row['decoded_frames_at_content'] = int(frames)
                    row['native_content_presented_uptime'] = content_uptime
                return
        require(child.poll() is None, 'The wrapper exited before confirming content on its owned display')
        time.sleep(.05)
    raise RuntimeError('The exact wrapper did not confirm content and an owned display within 8 seconds of video')


def stop_sample(android, child, root, prior_logs, out, row):
    owned, inspection_error = {}, None
    forced = False
    try:
        if child.poll() is None:
            for pid in child_processes(child.pid):
                owned[pid] = process_identity(pid)
    except Exception as error:
        inspection_error = error
    finally:
        if child.poll() is None:
            child.terminate()
        try:
            child.wait(timeout=10)
        except subprocess.TimeoutExpired:
            forced = True
            child.kill()
            child.wait(timeout=5)
    began = time.monotonic()
    matching = {}
    try:
        while time.monotonic() - began < 20:
            matching = matching_sessions(session_logs(root) - prior_logs, child.pid)
            live = [pid for pid, identity in owned.items() if identity and process_identity(pid) == identity]
            require(not any(event.get('event') == 'supervisor_cleanup_failed' for events in matching.values() for event in events),
                    'Exact benchmark supervisor reported a cleanup failure')
            if not live and matching and all(any(event.get('event') == 'supervisor_stopped' for event in events) for events in matching.values()):
                if android.idle(row.get('display')) and ('scid' not in row or not android.owns_forward(row['owned_forward'], row['scid'])):
                    break
            time.sleep(.05)
        else:
            raise RuntimeError('Exact benchmark supervisor did not confirm bounded cleanup before the next sample')
        row['cleanup'] = {'seconds': time.monotonic() - began, 'owned_process_identities_drained': len(owned),
                          'supervisor_logs_stopped_without_cleanup_failure': len(matching)}
        if inspection_error is not None:
            raise RuntimeError('Exact wrapper was reaped after process-tree inspection failed') from inspection_error
        require(not forced, 'Exact wrapper exceeded SIGTERM reap and required bounded SIGKILL')
    finally:
        for path in matching:
            (out/path.name).write_bytes(read_regular(path, 1_048_576))
            if event_log(path).exists():
                (out/event_log(path).name).write_bytes(read_regular(event_log(path), 1_048_576))


def cohorts(count):
    return [(connected, index) for index in range(1, count + 1)
            for connected in ([True, False] if index % 2 else [False, True])]


def summarize(rows):
    groups = {}
    for connected in (True, False):
        group = [row for row in rows if row['companion_connected'] is connected]
        boundaries = {}
        for boundary in ('local_preview_ms', 'first_presented_video_ms'):
            values = sorted(row[boundary] for row in group)
            boundaries[boundary] = {'n': len(values), 'p50': values[math.ceil(len(values)*.5)-1],
                                    'p95': values[math.ceil(len(values)*.95)-1]}
        groups['connected' if connected else 'disconnected'] = boundaries
    connected = groups['connected']['first_presented_video_ms']['p95']
    disconnected = groups['disconnected']['first_presented_video_ms']['p95']
    delta, ratio = connected - disconnected, connected / disconnected
    preview = all(group['local_preview_ms']['p95'] <= 100 for group in groups.values())
    video = delta <= 200 and ratio <= 1.1
    return {'passed': preview and video, 'execution_passed': True, 'groups': groups,
            'cold_preview_target_ms': 100, 'cold_preview_target_passed': preview,
            'video_connection_regression': {'p95_delta_ms': delta, 'p95_ratio': ratio,
                                            'maximum_delta_ms': 200, 'maximum_ratio': 1.1, 'passed': video}}


def summarize_mode(rows, mode):
    if mode == 'injected':
        return summarize(rows)
    comparison_rows = rows
    if mode == 'paired':
        comparison_rows = [dict(row['native_observation'], companion_connected=row['companion_connected']) for row in rows]
    result = summarize(comparison_rows)
    result['comparison_passed'], result['passed'] = result['passed'], None
    if mode == 'paired':
        result['paired_injected_groups'] = summarize(rows)['groups']
    return result


def broker_request(probe, root, serial, environment, operation, payload=None):
    result = subprocess.run([probe, '--companion-qa-root', str(root), '--serial', serial],
                            input=json.dumps({'operation': operation, 'payload': payload or {}}),
                            env=environment, text=True, check=True, capture_output=True, timeout=20)
    response = json.loads(result.stdout)
    require(response.get('status') == 'ok', f'Scoped broker request failed: {operation}')
    return response['data']


def broker_device(request, serial):
    devices = [device for device in request('status')['devices'] if device['serial'] == serial]
    require(len(devices) == 1, 'Expected exactly one scoped broker record for the owned emulator')
    return devices[0]


def check_cohort(request, baseline, connected):
    state = broker_device(request, baseline['serial'])
    require(state['device_id'] == baseline['device_id'] and state.get('trust_id') == baseline['trust_id']
            and state.get('connected') is connected and state.get('paired') is True and state.get('profile') == 'balanced',
            'Broker did not confirm the requested cohort and unchanged trust with Balanced profile')
    return state


def restore_sessions(path, before):
    if os.path.lexists(path):
        current = read_regular(path, 1_048_576)
        if before is None:
            path.unlink()
            return
        if current == before[0]:
            return
    if before is not None:
        with tempfile.TemporaryDirectory(prefix='preview-restore-', dir=path.parent) as directory:
            replacement = Path(directory)/path.name
            contents, mode = before
            replacement.write_bytes(contents)
            replacement.chmod(mode)
            os.replace(replacement, path)


def sample_launch(command, wrapper_env, mode, dylib, root, sample):
    arguments = list(command)
    environment = {key: value for key, value in wrapper_env.items() if not key.startswith(('DYLD_', 'DROIDALLY_PREVIEW_'))}
    if mode != 'native':
        require(dylib is not None, 'The injected observer dylib is required for this mode')
        environment.update(DYLD_INSERT_LIBRARIES=str(dylib),
                           DROIDALLY_PREVIEW_OBSERVATIONS=str(sample/'observation.json'), DROIDALLY_PREVIEW_TITLE=TITLE)
    token = native_path = None
    if mode != 'injected':
        token = secrets.token_hex(16)
        native_path = root/f'preview-observation-{token}.json'
        require(not os.path.lexists(native_path), 'The generated native observation path already exists')
        arguments.extend(['--companion-preview-observer', token])
    return arguments, environment, token, native_path


def run_wrappers(args, android, root, output, dylib, wrapper, wrapper_env, request, device, rows, native_v1):
    wrapper_command = [wrapper, '--wrapper', '--launch', args.package, '--name', TITLE, '--backend', 'native',
                       '--serial', args.serial, '--companion-qa-root', str(root)]
    if native_v1:
        wrapper_command.append('--companion-preview-metrics')
    if args.trace:
        wrapper_command.append('--companion-launch-trace')
    for number, (connected, index) in enumerate(cohorts(args.samples_per_cohort), 1):
        android.idle()
        if connected:
            request('connect', {'serial': args.serial})
        else:
            request('disconnect', {'device_id': device['device_id']})
        actual = check_cohort(request, device, connected)
        sample = output/f'{number:02d}'
        sample.mkdir(mode=0o700)
        observation = sample/'observation.json'
        command, environment, token, native_path = sample_launch(wrapper_command, wrapper_env, args.observer, dylib, root, sample)
        row = {'companion_connected': connected, 'actual_broker_connected': actual['connected'],
               'actual_broker_paired': actual['paired'], 'profile': actual['profile'], 'sample': index,
               'order': number, 'load_average_1_5_15_min': os.getloadavg()}
        if token is not None:
            row['native_observation_token'] = token
        rows.append(row)
        prior_logs = session_logs(root)
        with (sample/'wrapper.log').open('xb') as log:
            began = time.monotonic()
            child = subprocess.Popen(command, env=environment, stdout=log, stderr=subprocess.STDOUT)
            try:
                if args.observer == 'native':
                    row.update(wait_for_video(native_path, child, began, token=token, retained=observation))
                else:
                    row.update(wait_for_video(observation, child, began))
                    if args.observer == 'paired':
                        native = wait_for_video(native_path, child, began, token=token, retained=sample/'native-observation.json')
                        require(native['window_number'] == row['window_number'], 'The paired observers reported different windows')
                        row['native_observation'] = native
                        row['native_minus_injected_ms'] = {phase: native[phase] - row[phase]
                                                           for phase in ('local_preview_ms', 'first_presented_video_ms')}
                after = check_cohort(request, device, connected)
                row['after_video_broker_connected'] = after['connected']
                verify_content(android, root, child, prior_logs, row, native_v1=native_v1)
                if args.trace:
                    trace = root/f'launch-trace-{child.pid}.jsonl'
                    if trace.exists():
                        events = parse_log(read_regular(trace, 65_536, 0o600))
                        row['launch_trace_ms'] = {event['phase']: (event['uptime'] - began) * 1000 for event in events
                                                  if event['uptime'] >= began}
            except (Exception, KeyboardInterrupt) as error:
                row['sample_error'] = str(error) or type(error).__name__
                raise
            finally:
                try:
                    stop_sample(android, child, root, prior_logs, sample, row)
                except Exception as error:
                    row['cleanup_error'] = str(error)
                    raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True, help='Exact installed app copy outside the build directory')
    parser.add_argument('--qa-root', type=Path, required=True, help='Canonical private root of the already paired broker')
    parser.add_argument('--serial', choices=['emulator-5580'], required=True)
    parser.add_argument('--package', required=True, help='Exact installed disposable startup probe package')
    parser.add_argument('--target-receipt', type=Path, required=True, help='Scope-private preview-target.json for the probe')
    parser.add_argument('--broker-probe', type=Path, required=True)
    parser.add_argument('--wrapper-adb', type=Path, help='Optional scoped streaming delegate. Defaults to the copied app ADB.')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--observer', choices=OBSERVER_MODES, default='injected',
                        help='Use the injected QA observer by default, a signed native comparison, or paired diagnostic calibration')
    parser.add_argument('--trace', action='store_true')
    parser.add_argument('--host-context', default='unspecified')
    parser.add_argument('--samples-per-cohort', type=int, default=5)
    args = parser.parse_args()
    if not 5 <= args.samples_per_cohort <= 20:
        parser.error('--samples-per-cohort must be between 5 and 20')
    os.umask(0o077)
    output = args.output.absolute()
    output_path = output.resolve()
    root = args.qa_root
    if output_path == root.resolve() or root.resolve() in output_path.parents:
        parser.error('--output must be outside the private QA root')
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    rows = []
    acceptance_scopes = {'injected': 'original_injected_gate', 'native': 'native_comparison',
                         'paired': 'paired_calibration_diagnostic'}
    observer_entry_boundaries = {'injected': 'Objective-C dylib constructor', 'native': 'early Swift main entry',
                                 'paired': 'Objective-C dylib constructor and early Swift main entry in one process'}
    result = {'passed': False if args.observer == 'injected' else None, 'execution_passed': False,
              'host_context': args.host_context, 'rows': rows, 'observer': args.observer,
              'acceptance_scope': acceptance_scopes[args.observer],
              'observer_entry_boundary': observer_entry_boundaries[args.observer],
              'ordering': f'interleaved ABBA connected/disconnected, {args.samples_per_cohort} per cohort',
              'scope': 'Same installed executable --wrapper path; Balanced profile in both cohorts, paired saved trust with companion connected vs deliberately disconnected; no separate bundle identity or WindowServer paint/focus claim',
              'sampling': '10 ms public NSWindow/accessibility observer; process spawn includes dyld; first video may contain Android system decorations before app content',
              'package': args.package, 'serial': args.serial, 'trace': args.trace}
    try:
        private_directory(root)
        receipt = target_receipt(root, args.target_receipt, args.package, args.serial)
        require(not any(os.environ.get(variable) for variable in ADB_ENDPOINT_OVERRIDES), 'Refusing inherited ADB server endpoint overrides')
        environment = {key: value for key, value in os.environ.items() if not key.startswith(('DYLD_', 'DROIDALLY_'))}
        environment['ADB_MDNS'] = '0'
        app = args.app.resolve(strict=True)
        wrapper, native_v1 = verify_observable_app(app, args.observer)
        result['native_startup_observer_version'] = 1 if native_v1 else None
        require(native_v1 or args.trace,
                'This older app needs --trace for qa_video_metrics. Use an app advertising startup observer version 1 for quiet measurements.')
        bundled_adb = executable(app/'Contents/Resources/Runtime/bin/adb')
        wrapper_adb = executable(args.wrapper_adb) if args.wrapper_adb else bundled_adb
        probe = executable(args.broker_probe)
        wrapper_env = dict(environment, DROIDALLY_ADB=wrapper_adb)
        if args.wrapper_adb:
            wrapper_env.update({key: value for key, value in os.environ.items() if key == 'DROIDALLY_QA_TRACE'})
            wrapper_env['DROIDALLY_QA_REAL_ADB'] = bundled_adb
        result['wrapper_sha256'] = hashlib.sha256(Path(wrapper).read_bytes()).hexdigest()
        result['wrapper_adb_sha256'] = hashlib.sha256(Path(wrapper_adb).read_bytes()).hexdigest()
        result['broker_probe_sha256'] = hashlib.sha256(Path(probe).read_bytes()).hexdigest()
        lock_fd = os.open(root/'preview-benchmark.lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        with os.fdopen(lock_fd, 'wb') as lock:
            metadata = os.fstat(lock.fileno())
            require(stat.S_ISREG(metadata.st_mode) and metadata.st_uid == os.geteuid()
                    and metadata.st_nlink == 1 and stat.S_IMODE(metadata.st_mode) == 0o600,
                    'Unsafe preview benchmark lock')
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            audio = json.loads(read_regular(root/'audio-preferences.json', 1_048_576))
            require(audio.get('deviceAudioRoutes', {}).get(args.serial) == 'phone', 'Select Phone audio in the fixture scope before benchmarking')
            stream_receipts = root/'SessionReceipts'
            if os.path.lexists(stream_receipts):
                private_directory(stream_receipts)
                require(not any(stream_receipts.iterdir()), 'Start with no pre-existing streaming receipts in the QA root')
            android = AndroidGuard(bundled_adb, args.serial, receipt, environment)
            def request(operation, payload=None):
                return broker_request(probe, root, args.serial, environment, operation, payload)

            device = broker_device(request, args.serial)
            require(device.get('connected') is True and device.get('paired') is True and device.get('trust_id')
                    and device.get('profile') == 'balanced', 'Start with a connected, paired, scoped broker using Balanced')
            sessions = root/'sessions.json'
            before = (read_regular(sessions, 1_048_576), stat.S_IMODE(sessions.lstat().st_mode)) if os.path.lexists(sessions) else None
            observer_dir = (nullcontext() if args.observer == 'native' else
                            tempfile.TemporaryDirectory(prefix='preview-observer-', dir=root))
            with observer_dir as temporary:
                dylib = None
                if temporary is not None:
                    dylib = Path(temporary)/'preview-observer.dylib'
                    source = Path(__file__).resolve().with_name('verify-companion-window-observer.m')
                    result['observer_source_sha256'] = hashlib.sha256(source.read_bytes()).hexdigest()
                    subprocess.run(['/usr/bin/clang', '-dynamiclib', '-fobjc-arc', '-framework', 'AppKit', str(source), '-o', str(dylib)],
                                   check=True, capture_output=True, timeout=30)
                try:
                    run_wrappers(args, android, root, output, dylib, wrapper, wrapper_env, request, device, rows, native_v1)
                finally:
                    try:
                        request('connect', {'serial': args.serial})
                        check_cohort(request, device, True)
                    except Exception as error:
                        result['broker_restore_error'] = str(error)
                        raise
                    finally:
                        restore_sessions(sessions, before)
            result.update(summarize_mode(rows, args.observer))
    except (Exception, KeyboardInterrupt) as error:
        result['error'] = str(error) or type(error).__name__
        if isinstance(error, subprocess.CalledProcessError):
            result['command_status'] = error.returncode
        print(f'Preview benchmark stopped: {result["error"]}', flush=True)
    finally:
        (output/'results.json').write_text(json.dumps(result, indent=2) + '\n')
    if not result['execution_passed']:
        return 1
    print(json.dumps(result['groups']), flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
