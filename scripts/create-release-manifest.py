#!/usr/bin/env python3
"""Bind installer metadata to verified bytes; never infer notarization from text."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess

from release_artifacts import RELEASE_VERSION_PATTERN, verify_archives
from release_signing import RELEASE_TEAM_ID, run, source_revision, verify

if not __debug__:
    raise SystemExit('Release validation requires an unoptimized Python interpreter; remove -O/PYTHONOPTIMIZE.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--dmg', type=Path, required=True)
    parser.add_argument('--zip', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--evidence', type=Path)
    parser.add_argument('--require-notarized', action='store_true')
    parser.add_argument('--team-id')
    args = parser.parse_args()
    info = plistlib.loads((args.app / 'Contents/Info.plist').read_bytes())
    version, build = info['CFBundleShortVersionString'], info['CFBundleVersion']
    if not re.fullmatch(RELEASE_VERSION_PATTERN, version) or not re.fullmatch(r'[1-9][0-9]*', build):
        raise ValueError('Invalid app version/build')
    prefix = f'DroidAlly-{version}-arm64'
    if (info['LSMinimumSystemVersion'] != '26.0' or info['CFBundleIdentifier'] != 'com.sloopworks.droidally' or
            info['CFBundleExecutable'] != 'DroidAlly' or args.dmg.name != prefix + '.dmg' or
            args.zip.name != prefix + '.zip'):
        raise ValueError('Installer platform/name does not match the app')
    signing = 'ad_hoc_not_notarized'
    extra = {}
    if args.require_notarized:
        if args.team_id != RELEASE_TEAM_ID:
            raise ValueError(f'Notarized delivery requires --team-id {RELEASE_TEAM_ID}')
        verify(args.dmg, args.team_id, hardened=False)
        run(['/usr/bin/xcrun', 'stapler', 'validate', args.dmg])
        run(['/usr/sbin/spctl', '--assess', '--type', 'open', '--context', 'context:primary-signature', args.dmg])
        root = Path(__file__).resolve().parents[1]
        commit = source_revision(root)
        if info.get('DroidAllySourceCommit') != commit:
            raise ValueError('App source identity differs from the current committed candidate')
        signing = 'developer_id_notarized'
        extra = {'schema_version': 2, 'team_id': args.team_id, 'source_commit': commit, 'source_dirty': False}

    def verify_app(app):
        if args.require_notarized:
            verify(app, args.team_id)
            run(['/usr/bin/xcrun', 'stapler', 'validate', app])
            run(['/usr/sbin/spctl', '--assess', '--type', 'execute', app])
        else:
            run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app])
            signature = run(['/usr/bin/codesign', '-d', '--verbose=4', app])
            if 'Signature=adhoc' not in signature:
                raise ValueError('Developer ID artifacts need --require-notarized and --team-id')

    if run(['/usr/bin/lipo', '-archs', args.app / 'Contents/MacOS/DroidAlly']).strip() != 'arm64':
        raise ValueError('Installer expected an arm64 application executable')
    receipts = verify_archives(args.app, args.dmg, args.zip, verify_app)
    metadata = {'version': version, 'build': build, 'architecture': 'arm64', 'minimum_macos': '26.0',
        'size_bytes': args.dmg.stat().st_size, 'sha256': receipts['dmg_sha256'], 'signing': signing,
        'download_url': f'https://github.com/SloopWorks/DroidBridge/releases/download/v{version}/DroidAlly-{version}-arm64.dmg',
        'release_url': f'https://github.com/SloopWorks/DroidBridge/releases/tag/v{version}', **extra}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    manifest = (json.dumps(metadata, indent=2) + '\n').encode('utf-8')
    args.output.write_bytes(manifest)
    if args.evidence:
        args.evidence.write_text(json.dumps({'version': version, 'build': build, 'signing': signing,
                                            'manifest_sha256': hashlib.sha256(manifest).hexdigest(),
                                            **extra, **receipts}, indent=2) + '\n')
    print(f'Verified the mounted DMG and extracted ZIP against version {version} build {build} ({signing}).')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        raise SystemExit(str(error))
