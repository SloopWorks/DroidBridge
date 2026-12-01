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

from release_artifacts import APP_NAME, RELEASE_VERSION_PATTERN, publish_cohort
from release_signing import configuration, digest, notarize, run, sign, source_revision, verify

RECORD = 'resume-release.json'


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


def save_resume_record(stage, inputs, config):
    record = {**inputs, 'schema': 1, 'identity': config['identity'],
              'team': config['team'], 'app_upload_sha256': digest(stage / 'notarization.zip')}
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
    if (not isinstance(record, dict) or record.get('schema') != 1
            or record.get('identity') != config['identity'] or record.get('team') != config['team']):
        raise ValueError('The staged candidate belongs to a different signing identity.')
    if record.get('app_upload_sha256') != digest(stage / 'notarization.zip'):
        raise ValueError('The staged app archive changed. Restore the original archive before resuming.')
    return record


def finish(root, stage, inputs, config, *, resuming=False):
    version, build = inputs['version'], inputs['build']
    if not re.fullmatch(RELEASE_VERSION_PATTERN, version) or not re.fullmatch(r'[1-9][0-9]*', build):
        raise ValueError('Invalid package version or build.')
    output = Path(inputs['output'])
    cohort = stage / 'cohort'
    evidence = cohort / f'release-evidence-{version}-{build}'
    app = cohort / APP_NAME
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    if info.get('CFBundleShortVersionString') != version or info.get('CFBundleVersion') != build:
        raise ValueError('The staged app version or build changed.')
    developer = config['mode'] == 'developer-id'
    if developer:
        if info.get('DroidAllySourceCommit') != inputs['source_commit'] or source_revision(root) != inputs['source_commit']:
            raise ValueError('Resume from the committed source revision that prepared this candidate.')
        if resuming:
            verify(app, config['team'])
        else:
            save_resume_record(stage, inputs, config)
        print(f'Continue this candidate with scripts/package.sh --resume "{stage}"', flush=True)
        # The app ticket is carried into both of the final delivery archives.
        mask = os.umask(0o022)
        try:
            notarize(stage / 'notarization.zip', app, evidence, config)
        finally:
            os.umask(mask)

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
    print(run([sys.executable, root / 'scripts/create-release-manifest.py', '--app', app, '--dmg', dmg,
               '--zip', zipped, '--output', manifest, '--evidence', evidence / 'archive-verification.json',
               *manifest_args], timeout=300), end='')
    (evidence / 'package-inputs.json').write_text(json.dumps({
        'signing_mode': config['mode'], 'version': version, 'build': build, 'adb': inputs['adb'],
    }, indent=2) + '\n')
    (cohort / 'SHA256SUMS').write_text(''.join(f'{digest(path)}  {path.name}\n' for path in artifacts))
    return publish_cohort(cohort, output, config['mode'], version, build, resume=resuming)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--stage', required=True, type=Path)
    parser.add_argument('--resume', action='store_true')
    parser.add_argument('--version')
    parser.add_argument('--build')
    parser.add_argument('--output', type=Path)
    parser.add_argument('--adb')
    parser.add_argument('--source-commit')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    stage = args.stage.resolve(strict=True)
    if (args.stage.is_symlink() or not stage.is_dir() or stage.parent != (root / '.build').resolve()
            or not stage.name.startswith('droidally-package.') or stage.stat().st_uid != os.getuid()
            or stage.stat().st_mode & 0o077):
        raise ValueError('Choose the original private DroidAlly staging directory printed by this checkout.')
    config = configuration()
    with (stage / 'package.lock').open('ab') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError('This candidate is already being packaged.') from None
        if args.resume:
            inputs = resume_inputs(stage, config)
        else:
            if not all((args.version, args.build, args.output, args.adb)):
                parser.error('Preparing a new stage requires version, build, output and ADB inputs.')
            inputs = dict(version=args.version, build=args.build, output=str(args.output.absolute()),
                          adb=args.adb, source_commit=args.source_commit)
        published = finish(root, stage, inputs, config, resuming=args.resume)
        shutil.rmtree(stage)
    print(f'Packaged {published / APP_NAME} ({config["mode"]})')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        raise SystemExit(str(error))
