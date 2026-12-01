#!/usr/bin/env python3
"""Validate release inputs and publish a complete local artifact directory."""
import argparse
from contextlib import contextmanager
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

from release_signing import RELEASE_TEAM_ID, digest, run

APP_NAME = 'DroidAlly.app'
COMPANION_PACKAGE = 'com.sloopworks.droidally'
RELEASE_VERSION_PATTERN = r'(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)'
MAX_INSTALLER_BYTES = 268_435_456
ADHOC_MARKER = '.droidally-adhoc-cohort.json'


def companion_approval(environ=None):
    env = os.environ if environ is None else environ
    if not env.get('DROIDALLY_COMPANION_APK'):
        raise ValueError('Developer ID packaging requires an approved DROIDALLY_COMPANION_APK')
    fields = {'version_code': ('DROIDALLY_ANDROID_RELEASE_VERSION_CODE', r'[1-9][0-9]{0,9}'),
              'certificate_sha256': ('DROIDALLY_ANDROID_RELEASE_CERT_SHA256', r'[a-fA-F0-9]{64}'),
              'apk_sha256': ('DROIDALLY_ANDROID_RELEASE_APK_SHA256', r'[a-fA-F0-9]{64}')}
    approved = {}
    for field, (setting, pattern) in fields.items():
        value = env.get(setting, '')
        if not re.fullmatch(pattern, value):
            raise ValueError(f'Developer ID packaging requires the approved value of {setting}')
        approved[field] = value.lower()
    return approved


def verify_companion_apk(apk, build_tools, approval=None):
    apk_hash = digest(apk)
    if approval is not None and apk_hash != approval['apk_sha256']:
        raise ValueError('Companion APK does not match the approved APK SHA-256')
    signature_options = ['--print-certs', '--verbose'] if approval is not None else []
    signing = run([build_tools / 'apksigner', 'verify', *signature_options, apk])
    if approval is not None:
        certificates = re.findall(r'^Signer #\d+ certificate SHA-256 digest: ([a-fA-F0-9]{64})$',
                                  signing, re.MULTILINE)
        if [cert.lower() for cert in certificates] != [approval['certificate_sha256']]:
            raise ValueError('Companion APK signature does not match the approved production certificate')
    badging = run([build_tools / 'aapt', 'dump', 'badging', apk])
    package = re.search(r"^package: name='([^']+)' versionCode='([0-9]+)' versionName='([^']*)'",
                        badging, re.MULTILINE)
    if package is None or package[1] != COMPANION_PACKAGE:
        raise ValueError(f'Companion APK must use the production package {COMPANION_PACKAGE}')
    if approval is not None and package[2] != approval['version_code']:
        raise ValueError('Companion APK versionCode does not match the approved release')
    if re.search(r'^application-debuggable(?:\s|$)', badging, re.MULTILINE):
        raise ValueError('Companion APK must be a non-debuggable release build')
    return {**(approval or {}), 'apk_sha256': apk_hash, 'package': package[1],
            'version_code': package[2], 'version_name': package[3]}


def bundle_entries(app):
    if app.is_symlink() or not app.is_dir():
        raise ValueError(f'Expected a real {APP_NAME} directory')
    app = app.resolve(strict=True)
    for entry in (app, *sorted(app.rglob('*'))):
        name = entry.relative_to(app).as_posix()
        mode = entry.lstat().st_mode
        if stat.S_ISLNK(mode):
            target = os.readlink(entry)
            if os.path.isabs(target) or not entry.resolve(strict=True).is_relative_to(app):
                raise ValueError(f'Bundle symlink leaves the app: {name}')
        elif not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
            raise ValueError(f'Unsupported app bundle entry: {name}')
        yield name, entry, mode


def standard_install_mode(is_directory, mode):
    return 0o755 if is_directory or mode & 0o111 else 0o644


def normalize_app_permissions(app):
    # This runs on the unpublished bundle. The enclosing signing stage stays private.
    for _, entry, mode in bundle_entries(app):
        if not stat.S_ISLNK(mode):
            entry.chmod(standard_install_mode(stat.S_ISDIR(mode), mode))


def directory_inventory(directory):
    inventory = {}
    for name, entry, mode in bundle_entries(directory):
        if stat.S_ISLNK(mode):
            target = os.readlink(entry)
            identity = ('link', target)
        elif stat.S_ISREG(mode):
            # Compare launch permissions and bytes regardless of mount UID/GID.
            identity = ('file', stat.S_IMODE(mode), entry.stat().st_size, digest(entry))
        else:
            identity = ('directory', stat.S_IMODE(mode))
        inventory[name] = identity
    return inventory


def verify_install_permissions(inventory):
    for name, (kind, mode, *_) in inventory.items():
        if kind == 'link':
            continue
        expected = standard_install_mode(kind == 'directory', mode)
        if mode != expected:
            raise ValueError(f'App bundle has nonstandard install permissions at {name}: {mode:04o}, expected {expected:04o}')


def app_inventory(app):
    inventory = directory_inventory(app)
    verify_install_permissions(inventory)
    return inventory


def inventory_digest(inventory):
    return hashlib.sha256(json.dumps(inventory, sort_keys=True).encode()).hexdigest()


def application_payload(inventory, *, allow_ticket):
    # Apple's supplemental ticket does not replace the signed resource seal at
    # Contents/_CodeSignature/CodeResources.
    ticket = 'Contents/CodeResources'
    if ticket not in inventory:
        return inventory
    if not allow_ticket or inventory[ticket][0] != 'file':
        raise ValueError('The app has an unexpected supplemental notarization ticket.')
    return {name: entry for name, entry in inventory.items() if name != ticket}


def validate_zip_layout(archive, inventory, *, verify_payload=False):
    # ditto restores AppleDouble metadata during extraction. Admit only files
    # corresponding to the expected app, with its exact relative link targets.
    with zipfile.ZipFile(archive) as zipped:
        expected = {f'{APP_NAME}/{name}' if name != '.' else APP_NAME: value for name, value in inventory.items()}
        seen = set()
        for member in zipped.infolist():
            name = member.filename.removesuffix('/')
            if name in seen or PurePosixPath(name).as_posix() != name:
                raise ValueError('ZIP contains a noncanonical or duplicate entry')
            seen.add(name)
            mode = member.external_attr >> 16
            if name.startswith('__MACOSX/') and not member.is_dir():
                path = PurePosixPath(name).relative_to('__MACOSX')
                if (not path.name.startswith('._') or
                        str(path.with_name(path.name[2:])) not in expected or not stat.S_ISREG(mode)):
                    raise ValueError(f'ZIP contains unexpected metadata: {name}')
            elif name == '__MACOSX' or name.startswith('__MACOSX/'):
                directory = name.removeprefix('__MACOSX/')
                if not member.is_dir() or (name != '__MACOSX' and expected.get(directory, (None,))[0] != 'directory'):
                    raise ValueError(f'ZIP contains an unexpected metadata directory: {name}')
            else:
                value = expected.get(name)
                if value is None:
                    raise ValueError(f'ZIP contains an unexpected app entry: {name}')
                matches = (value[0] == 'directory' and member.is_dir() or
                           value[0] == 'file' and stat.S_ISREG(mode) and member.file_size == value[2] or
                           value[0] == 'link' and stat.S_ISLNK(mode) and
                           member.file_size == len(os.fsencode(value[1])) and zipped.read(member) == os.fsencode(value[1]))
                if not matches:
                    raise ValueError(f'ZIP app entry has a different type or link target: {name}')
                if value[0] != 'link' and stat.S_IMODE(mode) != value[1]:
                    raise ValueError(f'ZIP app entry has different install permissions: {name}')
                if verify_payload and value[0] == 'file':
                    hashed = hashlib.sha256()
                    with zipped.open(member) as contents:
                        while chunk := contents.read(1024 * 1024):
                            hashed.update(chunk)
                    if hashed.hexdigest() != value[3]:
                        raise ValueError(f'ZIP app entry has different bytes: {name}')
        if not expected.keys() <= seen:
            raise ValueError('ZIP is missing app bundle entries')


@contextmanager
def mounted_app(dmg):
    with tempfile.TemporaryDirectory(prefix='droidally-verify-dmg-') as directory:
        mount = Path(directory) / 'mounted'
        mount.mkdir()
        run(['/usr/bin/hdiutil', 'attach', '-readonly', '-nobrowse', '-noautoopen', '-mountpoint', mount, dmg])
        try:
            applications = mount / 'Applications'
            if not applications.is_symlink() or os.readlink(applications) != '/Applications':
                raise ValueError('DMG is missing its Applications installation shortcut')
            if {entry.name for entry in mount.iterdir()} != {APP_NAME, 'Applications'}:
                raise ValueError('DMG must contain only DroidAlly.app and the Applications installation shortcut')
            yield mount / APP_NAME
        finally:
            run(['/usr/bin/hdiutil', 'detach', mount])


def verify_archives(app, dmg, archive, verify_app):
    for installer in (dmg, archive):
        if installer.is_symlink() or not installer.is_file() or not 0 < installer.stat().st_size <= MAX_INSTALLER_BYTES:
            raise ValueError(f'Installer must be a regular file within the delivery size budget: {installer.name}')
    hashes = {path: digest(path) for path in (dmg, archive)}
    inventory = app_inventory(app)

    def verify_copy(candidate, label):
        actual = app_inventory(candidate)
        if actual != inventory:
            difference = sorted(name for name in actual.keys() | inventory.keys() if actual.get(name) != inventory.get(name))
            raise ValueError(f'{label} app differs from the signed candidate at {difference[0]}')
        verify_app(candidate)

    verify_app(app)
    with mounted_app(dmg) as candidate:
        verify_copy(candidate, 'DMG')
    validate_zip_layout(archive, inventory)
    with tempfile.TemporaryDirectory(prefix='droidally-verify-zip-') as directory:
        run(['/usr/bin/ditto', '-x', '-k', archive, directory])
        verify_copy(Path(directory) / APP_NAME, 'ZIP')
    if any(digest(path) != value for path, value in hashes.items()):
        raise ValueError('Installer bytes changed during verification')
    return {'app_inventory_sha256': inventory_digest(inventory),
            'app_entries': len(inventory), 'dmg_sha256': hashes[dmg], 'zip_sha256': hashes[archive]}


def rename_directory(source, destination, *, exchange=False):
    # A same-volume Darwin rename commits the directory at once. EXCL also
    # refuses an existing empty directory, unlike ordinary POSIX rename.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    flag = 0x00000002 if exchange else 0x00000004  # RENAME_SWAP or RENAME_EXCL
    if rename(os.fsencode(source), os.fsencode(destination), flag) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(destination))


def is_flat_adhoc_output(output):
    if not output.exists():
        return True
    children = {path.name for path in output.iterdir()}
    if not children:
        return True
    try:
        marker = json.loads((output / ADHOC_MARKER).read_text())
        return (marker['mode'] == 'adhoc' and set(marker['entries']) | {ADHOC_MARKER} == children)
    except (OSError, ValueError, KeyError, TypeError):
        return False


def resume_inventory(inventory, evidence, dmg):
    # Resume repeats these tool observations. Their wording can vary even
    # when every artifact, submission receipt and verification record agrees.
    observations = {f'{evidence}/gatekeeper.log'}
    for upload in ('notarization.zip', dmg):
        observations.update(f'{evidence}/{upload}.{suffix}' for suffix in ('notary.log', 'stapler.log'))
    return {name: identity[:2] if name in observations and identity[0] == 'file' else identity
            for name, identity in inventory.items()}


def publish_cohort(source, output, signing, version, build, *, resume=False, source_binding=None):
    if output.is_symlink():
        raise ValueError('Choose a real directory for DROIDALLY_OUTPUT_DIR')
    output = output.resolve()
    if not source.is_dir() or output.exists() and not output.is_dir():
        raise ValueError('The package stage and output must be directories')
    dmg, archive = f'DroidAlly-{version}-arm64.dmg', f'DroidAlly-{version}-arm64.zip'
    assets = {dmg, archive}
    if signing == 'developer-id':
        assets.update({'DroidAllyCompanion.apk', 'release-manifest.json', f'DroidAlly-{version}-corresponding-source.tar.gz'})
    evidence = f'release-evidence-{version}-{build}'
    entries = assets | {APP_NAME, 'SHA256SUMS', evidence}
    if {entry.name for entry in source.iterdir()} != entries:
        raise ValueError('Package stage does not contain exactly the expected delivery cohort')
    inventory = directory_inventory(source)
    hashes = {name: inventory[name][3] for name in assets if inventory.get(name, (None,))[0] == 'file'}
    checksums = [f'{value}  {name}' for name, value in hashes.items()]
    if len(hashes) != len(assets) or sorted((source / 'SHA256SUMS').read_text().splitlines()) != sorted(checksums):
        raise ValueError('Package stage checksums do not describe the exact delivery cohort')
    app_entries = {name.removeprefix(APP_NAME + '/'): identity for name, identity in inventory.items()
                   if name.startswith(APP_NAME + '/')}
    if inventory[APP_NAME][0] != 'directory':
        raise ValueError(f'Expected a real {APP_NAME} directory')
    app_entries['.'] = inventory[APP_NAME]
    verify_install_permissions(app_entries)
    verified = json.loads((source / evidence / 'archive-verification.json').read_text())
    expected_signing = 'developer_id_notarized' if signing == 'developer-id' else 'ad_hoc_not_notarized'
    for field, value in {'version': version, 'build': build, 'signing': expected_signing,
                         'app_inventory_sha256': inventory_digest(app_entries), 'dmg_sha256': hashes[dmg],
                         'zip_sha256': hashes[archive]}.items():
        if verified.get(field) != value:
            raise ValueError('Package stage differs from its verified app or delivery archives')
    if signing == 'developer-id':
        if verified.get('team_id') != RELEASE_TEAM_ID:
            raise ValueError(f'Public delivery requires the verified signing team {RELEASE_TEAM_ID}')
        if verified.get('manifest_sha256') != hashes['release-manifest.json']:
            raise ValueError('Release manifest differs from the verified cohort')
        manifest = json.loads((source / 'release-manifest.json').read_text())
        apk = json.loads((source / evidence / 'companion-input.json').read_text())
        source_receipt = f'{evidence}/corresponding-source.json'
        source_archive = f'DroidAlly-{version}-corresponding-source.tar.gz'
        if inventory.get(source_receipt, (None,))[0] != 'file':
            raise ValueError('Corresponding-source verification receipt is missing or invalid')
        actual_binding = {'archive_sha256': hashes[source_archive], 'receipt_sha256': inventory[source_receipt][3]}
        if source_binding is not None and actual_binding != source_binding:
            raise ValueError('Corresponding source or its verification receipt changed before publication')
        corresponding = json.loads((source / source_receipt).read_text())
        expected_manifest = {key: verified.get(key) for key in ('version', 'build', 'signing', 'source_commit', 'team_id')}
        expected_manifest['sha256'] = hashes[dmg]
        embedded_apk = app_entries.get('Contents/Resources/Companion/DroidAllyCompanion.apk')
        if any(manifest.get(field) != value for field, value in expected_manifest.items()):
            raise ValueError('Release manifest differs from the verified cohort')
        if (embedded_apk is None or embedded_apk[0] != 'file' or
                embedded_apk[3] != hashes['DroidAllyCompanion.apk'] or apk.get('apk_sha256') != hashes['DroidAllyCompanion.apk']):
            raise ValueError('Standalone or embedded companion APK differs from the approved APK')
        if (corresponding.get('droidally_commit') != verified.get('source_commit') or
                corresponding.get('archive_sha256') != hashes[source_archive]):
            raise ValueError('Corresponding source differs from the verified source cohort')
        if corresponding.get('app_payload_sha256') != inventory_digest(application_payload(app_entries, allow_ticket=True)):
            raise ValueError('Corresponding source was verified against a different signed app payload')
    output.parent.mkdir(parents=True, exist_ok=True)
    # Both lanes share a lock so a development directory exchange cannot move
    # a concurrent signed publisher's output root.
    acquired = os.open(output.parent, os.O_RDONLY)
    try:
        fcntl.flock(acquired, fcntl.LOCK_EX)
        flat = signing == 'adhoc' and is_flat_adhoc_output(output)
        destination = output if flat else output / signing / f'{version}-{build}'
        if resume and signing == 'developer-id' and (destination.exists() or destination.is_symlink()):
            if (destination.is_dir() and not destination.is_symlink() and
                    resume_inventory(directory_inventory(destination), evidence, dmg) == resume_inventory(inventory, evidence, dmg)):
                return destination
            raise ValueError(f'The published package at {destination} differs from this retained candidate. '
                             'Inspect the retained stage and the published release receipts.')
        destination.parent.mkdir(parents=True, exist_ok=True)
        directory = Path(tempfile.mkdtemp(prefix=f'.{destination.name}.droidally-package-', dir=destination.parent))
        staged = directory / 'candidate'
        staged_inode = None
        try:
            run(['/usr/bin/ditto', source, staged], timeout=300)
            if directory_inventory(staged) != inventory:
                raise ValueError('Package bytes changed while copying to the output filesystem')
            staged_inode = staged.stat().st_ino
            if flat:
                marker = {'mode': signing, 'version': version, 'build': build, 'entries': sorted(entries)}
                (staged / ADHOC_MARKER).write_text(json.dumps(marker, indent=2) + '\n')
            if flat and destination.exists():
                rename_directory(staged, destination, exchange=True)
            else:
                rename_directory(staged, destination)
        finally:
            if staged_inode is None or not staged.exists() or staged.stat().st_ino == staged_inode or not any(staged.iterdir()):
                shutil.rmtree(directory)
            else:
                print(f'Previous local cohort retained at {staged}', file=sys.stderr)
        return destination
    finally:
        os.close(acquired)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='operation', required=True)
    commands.add_parser('check-companion-approval')
    permissions = commands.add_parser('normalize-app-permissions')
    permissions.add_argument('--app', type=Path, required=True)
    apk = commands.add_parser('verify-companion')
    apk.add_argument('--apk', type=Path, required=True)
    apk.add_argument('--build-tools', type=Path, required=True)
    apk.add_argument('--require-approved', action='store_true')
    publish = commands.add_parser('publish')
    publish.add_argument('--source', type=Path, required=True)
    publish.add_argument('--output', type=Path, required=True)
    publish.add_argument('--signing', choices=['adhoc', 'developer-id'], required=True)
    publish.add_argument('--version', required=True)
    publish.add_argument('--build', required=True)
    args = parser.parse_args()
    if args.operation == 'check-companion-approval':
        companion_approval()
    elif args.operation == 'normalize-app-permissions':
        normalize_app_permissions(args.app)
    elif args.operation == 'verify-companion':
        approval = companion_approval() if args.require_approved else None
        print(json.dumps(verify_companion_apk(args.apk, args.build_tools, approval), indent=2))
    else:
        if not re.fullmatch(RELEASE_VERSION_PATTERN, args.version) or not re.fullmatch(r'[1-9][0-9]*', args.build):
            raise ValueError('Invalid package version/build')
        print(publish_cohort(args.source, args.output, args.signing, args.version, args.build))


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        raise SystemExit(str(error))
