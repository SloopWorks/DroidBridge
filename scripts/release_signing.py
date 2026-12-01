#!/usr/bin/env python3
"""Developer ID signing/notarization helpers. Never create or export credentials."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

RELEASE_TEAM_ID = '2XAXFD3872'


def run(argv, timeout=90):
    return subprocess.check_output([str(x) for x in argv], stderr=subprocess.STDOUT,
                                   text=True, timeout=timeout)


def digest(path):
    value = hashlib.sha256()
    with Path(path).open('rb') as stream:
        while data := stream.read(1024 * 1024):
            value.update(data)
    return value.hexdigest()


def source_revision(root):
    """Freeze the committed source identity before doing a public build."""
    commit = run(['/usr/bin/git', '-C', root, 'rev-parse', 'HEAD']).strip()
    if not re.fullmatch(r'[a-f0-9]{40}', commit):
        raise ValueError('Release requires an exact source commit')
    dirty = run(['/usr/bin/git', '-C', root, 'status', '--porcelain',
                 '--untracked-files=normal', '--', '.', ':!verification']).strip()
    if dirty:
        raise ValueError('Public release requires committed source inputs (verification logs excluded)')
    return commit


def validated_notary_profile(profile):
    if not isinstance(profile, str) or not re.fullmatch(r'[A-Za-z0-9_.-]{1,128}', profile):
        raise ValueError('Release signing needs a Keychain profile name in DROIDALLY_NOTARY_PROFILE')
    return profile


def configuration(environ=None, *, require_notary=True):
    env = os.environ if environ is None else environ
    mode = env.get('DROIDALLY_SIGNING_MODE', 'adhoc')
    if mode not in ('adhoc', 'developer-id'):
        raise ValueError('DROIDALLY_SIGNING_MODE must be adhoc or developer-id')
    identity = env.get('DROIDALLY_SIGNING_IDENTITY', '')
    team = env.get('DROIDALLY_DEVELOPMENT_TEAM', '')
    profile = env.get('DROIDALLY_NOTARY_PROFILE', '')
    if mode == 'developer-id':
        if not re.fullmatch(r'[A-Fa-f0-9]{40}', identity):
            raise ValueError('Release signing needs a certificate SHA-1 fingerprint in DROIDALLY_SIGNING_IDENTITY')
        if team != RELEASE_TEAM_ID:
            raise ValueError(f'Release signing needs DROIDALLY_DEVELOPMENT_TEAM={RELEASE_TEAM_ID}')
        if require_notary:
            validated_notary_profile(profile)
    return {'mode': mode, 'identity': identity.upper(), 'team': team, 'profile': profile}


def verify_signing_access(config):
    recovery = ('Unlock the login Keychain and authorize codesign to use the selected '
                'Developer ID key, then retry.')
    try:
        with tempfile.TemporaryDirectory(prefix='droidally-signing-probe-') as directory:
            probe = Path(directory) / 'DroidAllySigningProbe'
            shutil.copyfile('/usr/bin/true', probe)
            probe.chmod(0o700)
            run(['/usr/bin/codesign', '--force', '--sign', config['identity'],
                 '--timestamp=none', '--options', 'runtime', '--identifier',
                 'com.sloopworks.droidally.signing-probe', probe], timeout=15)
            verify(probe, config['team'], require_timestamp=False)
    except subprocess.TimeoutExpired:
        raise ValueError('Developer ID signing probe timed out. ' + recovery) from None
    except (OSError, ValueError, subprocess.CalledProcessError):
        raise ValueError('Developer ID signing probe failed. ' + recovery) from None


def preflight(config, *, check_notary=True):
    if config['mode'] == 'adhoc':
        return
    try:
        listing = run(['/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning'])
    except subprocess.TimeoutExpired:
        raise ValueError('Developer ID lookup timed out. Open Keychain Access, unlock the login Keychain, and retry.') from None
    except (OSError, subprocess.CalledProcessError):
        raise ValueError('Developer ID lookup failed. Open Keychain Access, unlock the login Keychain, and retry.') from None
    matches = re.findall(r'\b([A-Fa-f0-9]{40}) "(Developer ID Application:[^"\n]+)"', listing)
    if not any(key.upper() == config['identity'] and name.endswith('(' + config['team'] + ')')
               for key, name in matches):
        raise ValueError('The selected Developer ID Application identity/private key is unavailable for the expected team. '
                         'Check the identity in the unlocked login Keychain and confirm DROIDALLY_SIGNING_IDENTITY matches its fingerprint.')
    verify_signing_access(config)
    if check_notary:
        verify_notary_access(config)


def verify_notary_access(config):
    # Reads submission history only; detects missing/expired credentials before building.
    profile = validated_notary_profile(config['profile'])
    try:
        run(['/usr/bin/xcrun', 'notarytool', 'history', '--keychain-profile', profile,
             '--output-format', 'json'], timeout=45)
    except subprocess.TimeoutExpired:
        raise ValueError('Notarization history check timed out. Check network access to Apple’s notarization service and retry.') from None
    except (OSError, subprocess.CalledProcessError):
        raise ValueError('Notarization history check failed. Unlock the login Keychain, check the profile named by '
                         'DROIDALLY_NOTARY_PROFILE and its access to Apple’s notarization service, then retry.') from None


def verify(path, team, hardened=True, *, require_timestamp=True):
    if not re.fullmatch(r'[A-Z0-9]{10}', team):
        raise ValueError('Invalid expected signing team')
    requirement = ('anchor apple generic and certificate leaf[subject.OU] = "' + team +
                   '" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')
    argv = ['/usr/bin/codesign', '--verify', '--strict', '-R=' + requirement]
    if Path(path).is_dir():
        argv.append('--deep')
    run(argv + [path])
    details = run(['/usr/bin/codesign', '-d', '--verbose=4', path])
    if ('TeamIdentifier=' + team + '\n' not in details or
            'Authority=Developer ID Application:' not in details or 'Signature=adhoc' in details):
        raise ValueError('Code does not have the expected Developer ID identity')
    if hardened:
        flags = re.search(r'^CodeDirectory .*? flags=0x([0-9a-fA-F]+)\b', details, re.MULTILINE)
        if not flags or not (int(flags[1], 16) & 0x10000):
            raise ValueError('Executable is missing hardened runtime')
    has_timestamp = re.search(r'^Timestamp=.+$', details, re.MULTILINE) is not None
    if require_timestamp and not has_timestamp:
        raise ValueError('Developer ID signature is missing a secure timestamp')
    return {'team_id': team, 'developer_id': True, 'hardened_runtime': hardened,
            'secure_timestamp': has_timestamp}


def sign(path, config, disk_image=False, entitlements=None):
    if config['mode'] == 'adhoc':
        argv = ['/usr/bin/codesign', '--force', '--sign', '-']
        if entitlements:
            argv += ['--entitlements', entitlements]
        run(argv + [path])
        return
    argv = ['/usr/bin/codesign', '--force', '--sign', config['identity'], '--timestamp']
    if not disk_image:
        argv += ['--options', 'runtime']
    if entitlements:
        if disk_image:
            raise ValueError('Disk images cannot receive executable entitlements')
        argv += ['--entitlements', entitlements]
    run(argv + [path])
    verify(path, config['team'], hardened=not disk_image)


def prepare_adb(source, destination, config):
    """Preserve the source cache; publish a separately signed, source-bound cohort."""
    source = source.resolve(strict=True)
    if destination.exists() or destination.is_symlink():
        raise ValueError('Signed ADB destination already exists; choose a new build cohort')
    stage_tool = Path(__file__).with_name('stage-adb-runtime.py')
    run([os.sys.executable, stage_tool, '--adb', source / 'adb'])
    manifest = json.loads((source / 'adb-runtime.json').read_text())
    provenance = json.loads((source / 'BUILD_PROVENANCE.json').read_text())
    original_hash = digest(source / 'adb-runtime.json')
    if provenance['runtime_manifest_sha256'] != original_hash:
        raise ValueError('ADB source provenance does not match its input manifest')
    destination.parent.mkdir(parents=True, exist_ok=True)
    stage = Path(tempfile.mkdtemp(prefix='.adb-signing-', dir=destination.parent))
    try:
        shutil.copytree(source, stage, dirs_exist_ok=True, symlinks=True)
        for entry in manifest['files']:
            sign(stage / entry['name'], config)
            entry['size'] = (stage / entry['name']).stat().st_size
            entry['sha256'] = digest(stage / entry['name'])
        (stage / 'adb-runtime.json').write_text(json.dumps(manifest, sort_keys=True, indent=2) + '\n')
        provenance['distribution_signing'] = {'mode': config['mode'], 'team_id': config['team'],
            'build_runtime_manifest_sha256': original_hash,
            'build_provenance_sha256': digest(source / 'BUILD_PROVENANCE.json')}
        provenance['runtime_manifest_sha256'] = digest(stage / 'adb-runtime.json')
        (stage / 'BUILD_PROVENANCE.json').write_text(json.dumps(provenance, sort_keys=True, indent=2) + '\n')
        run([os.sys.executable, stage_tool, '--adb', stage / 'adb'])
        stage.rename(destination)
    finally:
        if stage.exists():
            shutil.rmtree(stage)


def _notary_output(command, log, timeout, on_failure):
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired as error:
        chunks = (error.stdout, error.stderr)
        log.write_text(''.join(value.decode('utf-8', errors='replace') if isinstance(value, bytes)
                               else value or '' for value in chunks))
        raise ValueError(on_failure) from None
    log.write_text(result.stdout + result.stderr)
    if result.returncode:
        raise ValueError(on_failure)
    try:
        data = json.loads(result.stdout)
    except (TypeError, ValueError):
        raise ValueError(on_failure) from None
    if not isinstance(data, dict):
        raise ValueError(on_failure)
    return data


def _submission_id(value):
    pattern = r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}'
    return value.lower() if isinstance(value, str) and re.fullmatch(pattern, value, re.IGNORECASE) else None


def _write_notary_state(path, state):
    with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, prefix='.notary-', delete=False) as stream:
        temporary = Path(stream.name)
        try:
            json.dump(state, stream)
            stream.write('\n')
            stream.flush()
            os.fsync(stream.fileno())
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


@contextmanager
def _locked_notary_paths(archive, staple_target, evidence, config, *, prepare):
    if config['mode'] != 'developer-id':
        raise ValueError('Notarization requires explicit developer-id mode')
    validated_notary_profile(config['profile'])
    archive = archive.resolve(strict=True)
    staple_target = staple_target.resolve(strict=True)
    if prepare:
        evidence.mkdir(parents=True, exist_ok=True)
    state_path = evidence / (archive.name + '.notary-submission.json')
    if not prepare and (evidence.is_symlink() or not state_path.is_file() or state_path.is_symlink()):
        raise ValueError('No unresolved notarization journal was retained for this upload and stage.')
    with (evidence / (archive.name + '.notary.lock')).open('ab') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError('Notarization for this staged artifact is already running.') from None
        yield archive, staple_target, state_path


def _notary_identity(archive, staple_target, config):
    return {'schema': 1, 'team': config['team'], 'archive_path': str(archive), 'staple_target': str(staple_target)}


def _read_notary_state(state_path, identity, archive_hash, *, allow_stapled):
    try:
        state = json.loads(state_path.read_text())
    except (OSError, ValueError):
        raise ValueError(f'The retained notarization receipt is unreadable. Inspect {state_path} before resubmitting.') from None
    if not isinstance(state, dict) or any(state.get(key) != value for key, value in identity.items()):
        raise ValueError('The retained notarization receipt belongs to a different archive, target or team.')
    hashes = (state.get('archive_sha256'), state.get('stapled_archive_sha256')) if allow_stapled else (state.get('archive_sha256'),)
    if archive_hash not in hashes:
        raise ValueError('The retained notarization receipt belongs to a different archive, target or team.')
    return state


def recover_notary_submission(archive, staple_target, evidence, config, recovered_id):
    submission_id = _submission_id(recovered_id)
    if submission_id is None:
        raise ValueError('Supply the exact notarization submission UUID from Apple’s history.')
    if (archive.is_symlink() or not archive.is_file() or staple_target.is_symlink() or
            not (archive.suffix == '.zip' and staple_target.suffix == '.app' and staple_target.is_dir() or
                 archive.suffix == '.dmg' and staple_target.suffix == '.dmg' and staple_target.is_file())):
        raise ValueError('Restore the original notarization upload and its staged staple target before recovery.')
    with _locked_notary_paths(archive, staple_target, evidence, config, prepare=False) as (archive, staple_target, state_path):
        archive_hash = digest(archive)
        state = _read_notary_state(state_path, _notary_identity(archive, staple_target, config), archive_hash, allow_stapled=False)
        if 'submission_id' not in state or 'stapled_archive_sha256' in state:
            raise ValueError('The retained notarization journal is incomplete or has already been stapled. Inspect the original stage.')
        if state['submission_id'] is not None:
            raise ValueError('A submission ID is already recorded for this archive. Resume the retained stage normally.')
        with tempfile.TemporaryDirectory(prefix='.notary-recovery-', dir=evidence) as directory:
            proof = Path(directory) / 'apple-log.json'
            try:
                run(['/usr/bin/xcrun', 'notarytool', 'log', submission_id,
                     '--keychain-profile', config['profile'], proof], timeout=90)
                if proof.is_symlink() or not proof.is_file() or not 0 < proof.stat().st_size <= 8_388_608:
                    raise ValueError('Invalid notarization log file')
                data = json.loads(proof.read_bytes())
            except (OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
                raise ValueError('Could not read Apple’s notarization log. Check the UUID and wait until Apple finishes processing it.') from None
            if not isinstance(data, dict) or _submission_id(data.get('jobId')) != submission_id:
                raise ValueError('Apple’s notarization log does not identify the requested submission UUID.')
            if data.get('status') != 'Accepted':
                raise ValueError('Apple has not accepted this submission. Check its status before recovering it.')
            received_hash = data.get('sha256')
            if not isinstance(received_hash, str) or received_hash.lower() != archive_hash or digest(archive) != archive_hash:
                raise ValueError('Apple’s notarization log does not match the exact retained upload SHA-256.')
            proof.replace(evidence / (archive.name + '.notary-recovery.json'))
        state['submission_id'] = submission_id
        _write_notary_state(state_path, state)
    return submission_id


def notarize(archive, staple_target, evidence, config):
    with _locked_notary_paths(archive, staple_target, evidence, config, prepare=True) as (archive, staple_target, state_path):
        _notarize_staged(archive, staple_target, evidence, state_path, config)


def _notarize_staged(archive, staple_target, evidence, state_path, config):
    archive_hash = digest(archive)
    identity = _notary_identity(archive, staple_target, config)
    options = ['--keychain-profile', config['profile'], '--output-format', 'json']
    upload_unknown = ('No submission ID was confirmed. Inspect Apple’s notarization history and the upload '
                      'log before submitting again. If Apple accepted the upload, use the retained stage’s '
                      f'--recover-submission command. Retained evidence is in {evidence}.')
    if state_path.exists():
        state = _read_notary_state(state_path, identity, archive_hash, allow_stapled=True)
        submission_id = _submission_id(state.get('submission_id'))
        if submission_id is None:
            raise ValueError(upload_unknown)
        if archive_hash == state.get('stapled_archive_sha256'):
            try:
                validation = run(['/usr/bin/xcrun', 'stapler', 'validate', staple_target])
            except subprocess.CalledProcessError:
                if archive == staple_target:
                    raise
                # A delivery copy can be recreated from its unchanged upload.
                # Check the existing submission again before stapling that copy.
            else:
                (evidence / (archive.name + '.stapler.log')).write_text(validation)
                return
    else:
        # The server may receive the upload even when the local command loses
        # its reply. A second invocation must reuse a confirmed ID or stop.
        state = {**identity, 'archive_sha256': archive_hash, 'submission_id': None}
        _write_notary_state(state_path, state)
        uploaded = _notary_output(['/usr/bin/xcrun', 'notarytool', 'submit', str(archive), *options],
                                  evidence / (archive.name + '.notary-upload.log'), 300, upload_unknown)
        submission_id = _submission_id(uploaded.get('id'))
        if submission_id is None:
            raise ValueError(upload_unknown)
        state['submission_id'] = submission_id
        _write_notary_state(state_path, state)

    wait_failure = (f'Apple has not confirmed submission {submission_id}. Rerun notarize with the same staged '
                    f'artifact and evidence directory to check that submission. Evidence is in {evidence}.')
    result = _notary_output(['/usr/bin/xcrun', 'notarytool', 'wait', submission_id, '--timeout', '15m', *options],
                            evidence / (archive.name + '.notary.log'), 960, wait_failure)
    (evidence / (archive.name + '.notary.json')).write_text(json.dumps(result, indent=2) + '\n')
    if _submission_id(result.get('id')) != submission_id:
        raise ValueError('Apple’s response did not identify the saved submission. Inspect the retained receipt.')
    if result.get('status') != 'Accepted':
        raise ValueError(f'Apple has not accepted submission {submission_id}. Inspect its status and notary log.')
    if digest(archive) != state['archive_sha256']:
        raise ValueError('The notarization archive changed while Apple processed it. Restore the submitted bytes.')
    run(['/usr/bin/xcrun', 'stapler', 'staple', staple_target])
    # Stapling a DMG changes its bytes. Record that exact result before
    # validating so a validation interruption cannot trigger a new upload.
    state['stapled_archive_sha256'] = digest(archive)
    _write_notary_state(state_path, state)
    validation = run(['/usr/bin/xcrun', 'stapler', 'validate', staple_target])
    (evidence / (archive.name + '.stapler.log')).write_text(validation)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=['preflight', 'preflight-signing', 'source-revision', 'sign', 'verify',
                                              'prepare-adb', 'notarize'])
    parser.add_argument('--path', type=Path)
    parser.add_argument('--source', type=Path)
    parser.add_argument('--destination', type=Path)
    parser.add_argument('--staple', type=Path)
    parser.add_argument('--evidence', type=Path)
    parser.add_argument('--disk-image', action='store_true')
    parser.add_argument('--entitlements', type=Path)
    args = parser.parse_args()
    config = configuration(require_notary=args.operation in ('preflight', 'notarize'))
    if args.operation in ('preflight', 'preflight-signing'):
        check_notary = args.operation == 'preflight'
        preflight(config, check_notary=check_notary)
        if config['mode'] == 'developer-id':
            suffix = ' Apple submission history is accessible.' if check_notary else ''
            print('Developer ID signed and verified a local probe.' + suffix)
    elif args.operation == 'source-revision':
        print(source_revision(Path(__file__).resolve().parents[1]))
    elif args.operation == 'sign' and args.path:
        sign(args.path, config, args.disk_image, args.entitlements)
    elif args.operation == 'verify' and args.path:
        if config['mode'] != 'developer-id':
            raise ValueError('Release verification requires developer-id mode')
        print(json.dumps(verify(args.path, config['team'], not args.disk_image)))
    elif args.operation == 'prepare-adb' and args.source and args.destination:
        prepare_adb(args.source, args.destination, config)
    elif args.operation == 'notarize' and args.path and args.staple and args.evidence:
        notarize(args.path, args.staple, args.evidence, config)
    else:
        parser.error('Missing operation-specific paths')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        raise SystemExit(str(error))
