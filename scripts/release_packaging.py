#!/usr/bin/env python3
"""Finish a prepared package and resume an interrupted Developer ID candidate."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

from release_artifacts import (APP_NAME, MAX_INSTALLER_BYTES, RELEASE_VERSION_PATTERN, app_inventory, application_payload,
                               inventory_digest, publish_cohort, validate_zip_layout)
from release_signing import (configuration, digest, notarize, recover_notary_submission, run, sign,
                             source_revision, verify, verify_notary_access)

RECORD = 'resume-release.json'
UPLOAD_RECOVERY = ('Restore the original signed app and notarization.zip in the retained stage, '
                   'or prepare a new candidate if the original inputs are unavailable.')
SOURCE_RECOVERY = ('Restore the original corresponding-source archive and its verification receipt, '
                   'or prepare a new candidate if the original inputs are unavailable.')


def archive_app(app, destination, stage):
    if destination.is_file():
        return
    with tempfile.TemporaryDirectory(prefix='.zip-', dir=stage) as work:
        staged = Path(work) / destination.name
        run(['/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', app, staged], timeout=300)
        staged.rename(destination)


def create_dmg(app, destination, config):
    if destination.is_file():
        return
    with tempfile.TemporaryDirectory(prefix='.dmg-', dir=destination.parent) as work:
        layout = Path(work) / 'volume'
        layout.mkdir()
        run(['/usr/bin/ditto', app, layout / APP_NAME], timeout=300)
        (layout / 'Applications').symlink_to('/Applications')
        staged = Path(work) / destination.name
        run(['/usr/bin/hdiutil', 'create', '-volname', 'DroidAlly', '-srcfolder', layout,
             '-format', 'UDZO', staged], timeout=300)
        if config['mode'] == 'developer-id':
            sign(staged, config, disk_image=True)
        staged.rename(destination)


def application_upload_hash(archive):
    try:
        if archive.is_symlink() or not archive.is_file() or not 0 < archive.stat().st_size <= MAX_INSTALLER_BYTES:
            raise ValueError('The original notarization ZIP is missing or is not a regular file within the delivery size budget.')
        return digest(archive)
    except (OSError, ValueError) as error:
        raise ValueError(f'{error} {UPLOAD_RECOVERY}') from None


def verify_application_upload(app, archive, *, resuming):
    try:
        payload = application_payload(app_inventory(app), allow_ticket=resuming)
        validate_zip_layout(archive, payload, verify_payload=True)
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
        raise ValueError(f'The staged app does not match the original notarization ZIP. {error} {UPLOAD_RECOVERY}') from None
    return payload


def verify_staged_companion(cohort, app_payload):
    standalone = cohort / 'DroidAllyCompanion.apk'
    embedded = app_payload.get('Contents/Resources/Companion/DroidAllyCompanion.apk')
    if (not embedded or embedded[0] != 'file' or standalone.is_symlink() or not standalone.is_file() or
            standalone.stat().st_size != embedded[2] or digest(standalone) != embedded[3]):
        raise ValueError('The staged standalone companion APK differs from the signed app payload.')


def verify_source_binding(root, app, archive, receipt, commit, app_payload_sha256, *, expected, legacy):
    try:
        if any(path.is_symlink() or not path.is_file() for path in (archive, receipt)) or not 0 < receipt.stat().st_size <= 65_536:
            raise ValueError('The corresponding-source archive or receipt is missing or invalid.')
        binding = {'archive_sha256': digest(archive), 'receipt_sha256': digest(receipt)}
        if expected is not None and binding != expected:
            raise ValueError('The corresponding source or its verification receipt changed after preparing the candidate.')
        staged = json.loads(receipt.read_bytes())
        if (not isinstance(staged, dict) or staged.get('droidally_commit') != commit or
                staged.get('archive_sha256') != binding['archive_sha256']):
            raise ValueError('The corresponding-source receipt does not describe this source archive.')
        if expected is None:
            with tempfile.TemporaryDirectory(prefix='.source-binding-', dir=receipt.parent) as directory:
                checked = Path(directory) / 'verified.json'
                run([sys.executable, root / 'scripts/verify-companion-source-archive.py', '--archive', archive,
                     '--app', app, '--expected-commit', commit, '--output', checked], timeout=300)
                verified = json.loads(checked.read_bytes())
                required = {'droidally_commit': commit, 'archive_sha256': binding['archive_sha256'],
                            'app_payload_sha256': app_payload_sha256}
                if not isinstance(verified, dict) or any(verified.get(key) != value for key, value in required.items()):
                    raise ValueError('Independent source verification did not identify the exact signed app payload.')
                if digest(archive) != binding['archive_sha256'] or digest(receipt) != binding['receipt_sha256']:
                    raise ValueError('The corresponding source changed during independent verification.')
                if legacy and 'app_payload_sha256' not in staged and {**staged, 'app_payload_sha256': app_payload_sha256} == verified:
                    checked.replace(receipt)
                    staged = verified
                    binding['receipt_sha256'] = digest(receipt)
                elif verified != staged:
                    raise ValueError('The retained source receipt differs from independent source verification.')
        if staged.get('app_payload_sha256') != app_payload_sha256:
            raise ValueError('The corresponding source was verified against a different signed app payload.')
    except (OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        detail = 'Independent corresponding-source verification failed.' if isinstance(error, (subprocess.CalledProcessError, subprocess.TimeoutExpired)) else str(error)
        raise ValueError(f'{detail} {SOURCE_RECOVERY}') from None
    return binding


def save_resume_record(stage, inputs, config, upload_hash, source_binding):
    record = {**inputs, 'schema': 2, 'identity': config['identity'], 'team': config['team'],
              'app_upload_sha256': upload_hash, 'source_binding': source_binding}
    with tempfile.NamedTemporaryFile(mode='w', dir=stage, prefix='.resume-', delete=False) as stream:
        temporary = Path(stream.name)
        try:
            json.dump(record, stream)
            stream.flush()
            os.fsync(stream.fileno())
            temporary.replace(stage / RECORD)
        finally:
            temporary.unlink(missing_ok=True)


def resume_inputs(stage, config):
    if config['mode'] != 'developer-id':
        raise ValueError('Resuming a signed stage requires DROIDALLY_SIGNING_MODE=developer-id.')
    try:
        record = json.loads((stage / RECORD).read_text())
    except (OSError, ValueError):
        raise ValueError('This stage did not reach the signed packaging checkpoint. Check the original build output.') from None
    required = ('version', 'build', 'output', 'adb', 'source_commit')
    if (not isinstance(record, dict) or type(record.get('schema')) is not int or record['schema'] not in (1, 2) or
            any(not isinstance(record.get(field), str) or not record[field] for field in required)):
        raise ValueError(f'The signed packaging checkpoint is incomplete. {UPLOAD_RECOVERY}')
    if record.get('identity') != config['identity'] or record.get('team') != config['team']:
        raise ValueError('The staged candidate belongs to a different signing identity.')
    if record.get('app_upload_sha256') != application_upload_hash(stage / 'notarization.zip'):
        raise ValueError(f'The staged app archive changed. {UPLOAD_RECOVERY}')
    if record['schema'] == 2:
        binding = record.get('source_binding')
        if (not isinstance(binding, dict) or set(binding) != {'archive_sha256', 'receipt_sha256'} or
                any(not isinstance(value, str) or not re.fullmatch(r'[a-f0-9]{64}', value) for value in binding.values())):
            raise ValueError(f'The checkpoint lacks an exact corresponding-source identity. {SOURCE_RECOVERY}')
    return record


def finish(root, stage, inputs, config, *, resuming=False, prepare_signed=False, recovery=None):
    version, build = inputs['version'], inputs['build']
    if not re.fullmatch(RELEASE_VERSION_PATTERN, version) or not re.fullmatch(r'[1-9][0-9]*', build):
        raise ValueError('Invalid package version or build.')
    output = Path(inputs['output'])
    cohort = stage / 'cohort'
    evidence = cohort / f'release-evidence-{version}-{build}'
    app = cohort / APP_NAME
    developer = config['mode'] == 'developer-id'
    if prepare_signed and (not developer or resuming):
        raise ValueError('Private preparation requires a new Developer ID stage.')
    if prepare_signed and output.resolve().is_relative_to(stage):
        raise ValueError('Choose a release output outside the retained private stage.')
    if recovery is not None and (not resuming or not developer or recovery[0] not in ('app', 'dmg')):
        raise ValueError('Submission recovery requires a Developer ID resume stage and an app or dmg upload kind.')
    source_binding = None
    try:
        info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
        if not isinstance(info, dict):
            raise ValueError('App metadata must be a plist dictionary')
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        if not developer:
            raise
        raise ValueError(f'The staged app metadata is missing or invalid. {UPLOAD_RECOVERY}') from error
    if info.get('CFBundleShortVersionString') != version or info.get('CFBundleVersion') != build:
        raise ValueError('The staged app version or build changed.')
    if developer:
        if info.get('DroidAllySourceCommit') != inputs['source_commit'] or source_revision(root) != inputs['source_commit']:
            raise ValueError('Resume from the committed source revision that prepared this candidate.')
        upload = stage / 'notarization.zip'
        upload_hash = application_upload_hash(upload)
        if resuming and upload_hash != inputs.get('app_upload_sha256'):
            raise ValueError(f'The staged app archive changed. {UPLOAD_RECOVERY}')
        expected_payload = verify_application_upload(app, upload, resuming=resuming)
        if application_upload_hash(upload) != upload_hash:
            raise ValueError(f'The staged app archive changed while being verified. {UPLOAD_RECOVERY}')
        verify_staged_companion(cohort, expected_payload)
        if resuming or prepare_signed:
            verify(app, config['team'])
        legacy = resuming and inputs['schema'] == 1
        source_archive = cohort / f'DroidAlly-{version}-corresponding-source.tar.gz'
        source_binding = verify_source_binding(root, app, source_archive, evidence / 'corresponding-source.json',
                                               inputs['source_commit'], inventory_digest(expected_payload),
                                               expected=inputs['source_binding'] if resuming and not legacy else None,
                                               legacy=legacy)
        if not resuming or legacy:
            save_resume_record(stage, inputs, config, upload_hash, source_binding)
        if recovery is not None:
            kind, submitted = recovery
            if kind == 'app':
                recovered = recover_notary_submission(upload, app, evidence, config, submitted)
            else:
                disk_image = f'DroidAlly-{version}-arm64.dmg'
                recovered = recover_notary_submission(stage / disk_image, cohort / disk_image, evidence, config, submitted)
            print(f'Recovered submission {recovered}. Continue with scripts/package.sh --resume "{stage}"', flush=True)
            return None
        print(f'Continue this candidate with scripts/package.sh --resume "{stage}"', flush=True)
        if prepare_signed:
            return None
        # The app ticket is carried into both of the final delivery archives.
        mask = os.umask(0o022)
        try:
            notarize(upload, app, evidence, config)
        finally:
            os.umask(mask)
        stapled_inventory = app_inventory(app)
        if (application_payload(stapled_inventory, allow_ticket=True) != expected_payload or
                application_upload_hash(upload) != upload_hash):
            raise ValueError(f'The signed app or its original notarization ZIP changed while stapling. {UPLOAD_RECOVERY}')

    prefix = f'DroidAlly-{version}-arm64'
    dmg, zipped = cohort / (prefix + '.dmg'), cohort / (prefix + '.zip')
    archive_app(app, zipped, stage)
    manifest = evidence / 'local-release-manifest.json'
    manifest_args = []
    artifacts = [dmg, zipped]
    if developer:
        # Stapling writes to the disk image. Retain the original signed bytes
        # so a retry keeps the exact upload and its saved submission ID.
        upload = stage / dmg.name
        create_dmg(app, upload, config)
        if not dmg.is_file():
            with tempfile.TemporaryDirectory(prefix='.delivery-', dir=stage) as work:
                copy = Path(work) / dmg.name
                run(['/usr/bin/ditto', upload, copy], timeout=300)
                copy.rename(dmg)
        notarize(upload, dmg, evidence, config)
        (evidence / 'gatekeeper.log').write_text(run(['/usr/sbin/spctl', '--assess', '--type',
                                                      'execute', '--verbose=2', app]))
        manifest = cohort / 'release-manifest.json'
        manifest_args = ['--require-notarized', '--team-id', config['team']]
        artifacts += [cohort / 'DroidAllyCompanion.apk',
                      cohort / f'DroidAlly-{version}-corresponding-source.tar.gz', manifest]
    else:
        create_dmg(app, dmg, config)
    archive_receipt = evidence / 'archive-verification.json'
    print(run([sys.executable, root / 'scripts/create-release-manifest.py', '--app', app, '--dmg', dmg,
               '--zip', zipped, '--output', manifest, '--evidence', archive_receipt,
               *manifest_args], timeout=300), end='')
    if developer:
        verified = json.loads(archive_receipt.read_text())
        if verified.get('app_inventory_sha256') != inventory_digest(stapled_inventory):
            raise ValueError(f'The delivery archives do not contain the exact stapled app. {UPLOAD_RECOVERY}')
    (evidence / 'package-inputs.json').write_text(json.dumps({
        'signing_mode': config['mode'], 'version': version, 'build': build, 'adb': inputs['adb'],
    }, indent=2) + '\n')
    (cohort / 'SHA256SUMS').write_text(''.join(f'{digest(path)}  {path.name}\n' for path in artifacts))
    return publish_cohort(cohort, output, config['mode'], version, build, resume=resuming, source_binding=source_binding)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--stage', required=True, type=Path)
    operation = parser.add_mutually_exclusive_group()
    operation.add_argument('--resume', action='store_true')
    operation.add_argument('--prepare-signed', action='store_true')
    parser.add_argument('--version')
    parser.add_argument('--build')
    parser.add_argument('--output', type=Path)
    parser.add_argument('--adb')
    parser.add_argument('--source-commit')
    parser.add_argument('--recover-submission', nargs=2, metavar=('KIND', 'UUID'))
    args = parser.parse_args()
    if args.recover_submission is not None and not args.resume:
        parser.error('--recover-submission requires --resume with the original stage')
    root = Path(__file__).resolve().parents[1]
    stage = args.stage.resolve(strict=True)
    if (args.stage.is_symlink() or not stage.is_dir() or stage.parent != (root / '.build').resolve()
            or not stage.name.startswith('droidally-package.') or stage.stat().st_uid != os.getuid()
            or stage.stat().st_mode & 0o077):
        raise ValueError('Choose the original private DroidAlly staging directory printed by this checkout.')
    config = configuration(require_notary=not args.prepare_signed)
    with (stage / 'package.lock').open('ab') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError('This candidate is already being packaged.') from None
        if args.resume:
            inputs = resume_inputs(stage, config)
            verify_notary_access(config)
        else:
            if not all((args.version, args.build, args.output, args.adb)):
                parser.error('Preparing a new stage requires version, build, output and ADB inputs.')
            inputs = dict(version=args.version, build=args.build, output=str(args.output.absolute()),
                          adb=args.adb, source_commit=args.source_commit)
        published = finish(root, stage, inputs, config, resuming=args.resume,
                           prepare_signed=args.prepare_signed, recovery=args.recover_submission)
        if args.prepare_signed:
            print(f'Prepared private Developer ID stage without notarization: {stage}')
        if published is None:
            return
        shutil.rmtree(stage)
    print(f'Packaged {published / APP_NAME} ({config["mode"]})')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        raise SystemExit(str(error))
