#!/usr/bin/env python3
"""Local fixtures for APK admission, actual delivery archives, and publication."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

from release_artifacts import (APP_NAME, app_inventory, companion_approval, inventory_digest, normalize_app_permissions,
                               publish_cohort, validate_zip_layout, verify_companion_apk)
from release_signing import digest, run

SCRIPTS = Path(__file__).resolve().parent
APK_SDK = Path(os.environ.get('ANDROID_HOME', str(Path.home() / 'Library/Android/sdk')))
APK_TOOLS = APK_SDK / 'build-tools/35.0.0'
APK_FRAMEWORK = APK_SDK / 'platforms/android-35/android.jar'
VERSION = '0.2.0'
DMG, ZIP = (f'DroidAlly-{VERSION}-arm64.{suffix}' for suffix in ('dmg', 'zip'))


class ReleaseArtifactTests(unittest.TestCase):
    def setUp(self):
        self.files = tempfile.TemporaryDirectory(prefix='droidally-release-artifacts-')
        self.addCleanup(self.files.cleanup)
        self.root = Path(self.files.name).resolve()

    def test_release_companion_requires_explicit_complete_approval(self):
        approved = {'DROIDALLY_COMPANION_APK': '/tmp/fixture.apk',
                    'DROIDALLY_ANDROID_RELEASE_VERSION_CODE': '13',
                    'DROIDALLY_ANDROID_RELEASE_CERT_SHA256': 'a' * 64,
                    'DROIDALLY_ANDROID_RELEASE_APK_SHA256': 'b' * 64}
        self.assertEqual(companion_approval(approved)['version_code'], '13')
        for key in approved:
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                companion_approval({name: value for name, value in approved.items() if name != key})

    def test_normalizes_only_bundle_modes_under_a_private_umask(self):
        app, executable, info = self.make_permission_fixture()
        link = app / 'Executable'
        link.symlink_to('Contents/MacOS/DroidAlly')
        with self.assertRaisesRegex(ValueError, 'nonstandard install permissions at \\.'):
            app_inventory(app)
        run(['/bin/bash', '-c', 'umask 077; exec "$@"', 'normalize-app', sys.executable,
             SCRIPTS / 'release_artifacts.py', 'normalize-app-permissions', '--app', app])
        self.assertEqual(stat.S_IMODE(app.parent.stat().st_mode), 0o700)
        self.assertEqual(executable.read_bytes(), b'executable fixture')
        self.assertEqual(info.read_bytes(), b'plist fixture')
        self.assertEqual(os.readlink(link), 'Contents/MacOS/DroidAlly')
        inventory = app_inventory(app)
        for entry in (app, app / 'Contents', executable.parent, executable):
            self.assertEqual(inventory[entry.relative_to(app).as_posix()][1], 0o755)
        self.assertEqual(inventory['Contents/Info.plist'][1], 0o644)
        outside = app.parent / 'outside'
        outside.touch(mode=0o600)
        (app / 'escape').symlink_to('../outside')
        with self.assertRaisesRegex(ValueError, 'symlink leaves the app'):
            normalize_app_permissions(app)
        self.assertEqual(stat.S_IMODE(outside.stat().st_mode), 0o600)

    def test_rejects_nonstandard_bundle_and_zip_install_modes(self):
        app, executable, info = self.make_permission_fixture()
        normalize_app_permissions(app)
        inventory = app_inventory(app)
        for index, (entry, mode) in enumerate(((app, 0o700), (executable.parent, 0o700),
                                                (executable, 0o700), (info, 0o600))):
            name = entry.relative_to(app).as_posix()
            entry.chmod(mode)
            with self.subTest(entry=name):
                with self.assertRaisesRegex(ValueError, f'install permissions at {re.escape(name)}'):
                    app_inventory(app)
                archive = self.root / f'private-mode-{index}.zip'
                run(['/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', app, archive])
                with self.assertRaisesRegex(ValueError, 'ZIP app entry has different install permissions'):
                    validate_zip_layout(archive, inventory)
            entry.chmod(inventory[name][1])
        archive = self.root / 'standard-modes.zip'
        run(['/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', app, archive])
        validate_zip_layout(archive, inventory)

    @unittest.skipUnless((APK_TOOLS / 'aapt').exists() and (APK_TOOLS / 'apksigner').exists()
                         and APK_FRAMEWORK.exists() and shutil.which('keytool'), 'Android build tools or JDK unavailable')
    def test_real_signed_apk_checks_release_identity_in_both_packaging_modes(self):
        fixture_key = self.root / 'fixture.jks'
        run([shutil.which('keytool'), '-genkeypair', '-keystore', fixture_key, '-storepass', 'local-fixture',
             '-keypass', 'local-fixture', '-alias', 'fixture', '-keyalg', 'RSA', '-keysize', '2048',
             '-validity', '1', '-dname', 'CN=Local DroidAlly Release Test', '-noprompt'])

        def make_apk(name, package, debug=False):
            root = self.root / name
            root.mkdir()
            manifest = root / 'AndroidManifest.xml'
            manifest.write_text(f'<manifest xmlns:android="http://schemas.android.com/apk/res/android" '
                                f'package="{package}" android:versionCode="13" android:versionName="0.2.0">'
                                f'<uses-sdk android:minSdkVersion="33"/><application '
                                f'android:debuggable="{str(debug).lower()}"/></manifest>')
            apk = root / 'unsigned.apk'
            signed = root / 'signed.apk'
            run([APK_TOOLS / 'aapt', 'package', '-f', '-M', manifest, '-I', APK_FRAMEWORK, '-F', apk])
            run([APK_TOOLS / 'apksigner', 'sign', '--ks', fixture_key, '--ks-pass', 'pass:local-fixture',
                 '--ks-key-alias', 'fixture', '--out', signed, apk])
            return signed

        app_id = 'com.sloopworks.droidally'
        expected = make_apk('expected', app_id)
        details = run([APK_TOOLS / 'apksigner', 'verify', '--print-certs', expected])
        certificate = re.search(r'^Signer #1 certificate SHA-256 digest: ([a-f0-9]{64})$', details, re.MULTILINE)[1]
        approval = {'version_code': '13', 'certificate_sha256': certificate, 'apk_sha256': digest(expected)}
        accepted = verify_companion_apk(expected, APK_TOOLS, approval)
        self.assertEqual(accepted, {**approval, 'package': app_id, 'version_name': VERSION})
        self.assertEqual(verify_companion_apk(expected, APK_TOOLS),
                         {'apk_sha256': approval['apk_sha256'], 'package': app_id,
                          'version_code': '13', 'version_name': VERSION})
        for key, value, message in [('version_code', '12', 'versionCode'),
                                    ('certificate_sha256', '0' * 64, 'production certificate'),
                                    ('apk_sha256', '0' * 64, 'APK SHA-256')]:
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, message):
                verify_companion_apk(expected, APK_TOOLS, {**approval, key: value})
        unexpected = (('development', app_id + '.dev', False, 'production package'),
                      ('debuggable', app_id, True, 'non-debuggable'))
        for name, package, debuggable, message in unexpected:
            different = make_apk(name, package, debuggable)
            for candidate_approval in (None, {**approval, 'apk_sha256': digest(different)}):
                with self.subTest(name=name, approved=candidate_approval is not None), self.assertRaisesRegex(ValueError, message):
                    verify_companion_apk(different, APK_TOOLS, candidate_approval)

    def test_manifest_checks_real_mounted_dmg_and_extracted_zip(self):
        version = '1.4.12'
        candidate = self.make_app('candidate', 'cohort one', version)
        other = self.make_app('different', 'cohort two', version)
        missing_shortcut = self.make_app('missing-shortcut', 'cohort one', version)
        original_dmg, original_zip = self.make_archives(candidate, version)
        different_dmg, different_zip = self.make_archives(other, version)
        shortcut_free_dmg, _ = self.make_archives(missing_shortcut, version, applications_target=None)
        wrong_shortcut_dmg, _ = self.make_archives(self.make_app('wrong-shortcut', 'cohort one', version), version,
                                                   applications_target='/Users/Shared')
        extra_images = [self.make_archives(self.make_app(case, 'cohort one', version), version, extra_file=filename)[0]
                        for case, filename in [('extra-visible', 'Extra Install Instructions.txt'),
                                               ('extra-hidden', '.extra-install-instructions')]]
        manifest, evidence = self.root / 'release-manifest.json', self.root / 'evidence.json'

        def create(dmg, archive):
            return subprocess.run([sys.executable, str(SCRIPTS / 'create-release-manifest.py'),
                                   '--app', str(candidate), '--dmg', str(dmg), '--zip', str(archive),
                                   '--output', str(manifest), '--evidence', str(evidence)],
                                  text=True, capture_output=True, timeout=60)

        invalid = (
            (different_dmg, original_zip, 'DMG app differs from the signed candidate'),
            (original_dmg, different_zip, 'ZIP app differs from the signed candidate'),
            (shortcut_free_dmg, original_zip, 'DMG is missing its Applications installation shortcut'),
            (wrong_shortcut_dmg, original_zip, 'DMG is missing its Applications installation shortcut'),
            *((dmg, original_zip, 'DMG must contain only DroidAlly.app') for dmg in extra_images),
        )
        for dmg, archive, problem in invalid:
            with self.subTest(dmg=dmg, archive=archive, problem=problem):
                result = create(dmg, archive)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(problem, result.stderr)
                self.assertFalse(manifest.exists())
                self.assertFalse(evidence.exists())
        result = create(original_dmg, original_zip)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(digest(original_dmg), manifest.read_text())
        self.assertIn(digest(original_zip), evidence.read_text())
        self.assertEqual(json.loads(evidence.read_text())['manifest_sha256'], digest(manifest))
        self.assertEqual(json.loads(manifest.read_text())['version'], version)
        self.assertIn(f'/releases/download/v{version}/DroidAlly-{version}-arm64.dmg', manifest.read_text())

    def test_packager_refuses_noncanonical_version_before_output(self):
        output = self.root / 'output'
        env = {key: value for key, value in os.environ.items() if not key.startswith('DROIDALLY_')}
        env.update(DROIDALLY_VERSION='01.4.12', DROIDALLY_OUTPUT_DIR=str(output))
        result = subprocess.run(['/bin/bash', str(SCRIPTS / 'package.sh')], env=env,
                                text=True, capture_output=True, timeout=30)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('without leading zeroes', result.stderr)
        self.assertFalse(output.exists())

    def test_manifest_refuses_a_nonrelease_team_before_verifying_the_installer(self):
        app = self.make_app('candidate', 'cohort one', VERSION)
        manifest = self.root / 'release-manifest.json'
        result = subprocess.run([sys.executable, str(SCRIPTS / 'create-release-manifest.py'),
                                 '--app', str(app), '--dmg', str(self.root / DMG), '--zip', str(self.root / ZIP),
                                 '--output', str(manifest), '--require-notarized', '--team-id', 'AAAAAAAAAA'],
                                text=True, capture_output=True, timeout=30)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('requires --team-id 2XAXFD3872', result.stderr)
        self.assertFalse(manifest.exists())

    def test_concurrent_signed_publication_keeps_one_complete_cohort(self):
        output = self.root / 'output'
        candidates = [self.make_cohort('first', '21', 'developer-id'), self.make_cohort('second', '21', 'developer-id')]

        def publish(stage):
            return subprocess.run([sys.executable, str(SCRIPTS / 'release_artifacts.py'), 'publish',
                                   '--source', str(stage), '--output', str(output), '--signing', 'developer-id',
                                   '--version', VERSION, '--build', '21'], text=True, capture_output=True, timeout=30)

        with ThreadPoolExecutor(2) as executor:
            results = list(executor.map(publish, candidates))
        self.assertEqual(sorted(result.returncode for result in results), [0, 1])
        selected = candidates[next(index for index, result in enumerate(results) if result.returncode == 0)]
        destination = output / 'developer-id' / f'{VERSION}-21'
        self.assertEqual({path.name for path in destination.iterdir()}, {path.name for path in selected.iterdir()})
        for file in (DMG, ZIP, 'DroidAllyCompanion.apk', 'release-manifest.json', 'SHA256SUMS'):
            self.assertEqual((destination / file).read_bytes(), (selected / file).read_bytes())
        development = self.make_cohort('development', '22', 'adhoc')
        self.assertEqual(publish_cohort(development, output, 'adhoc', VERSION, '22'), output / 'adhoc' / f'{VERSION}-22')
        self.assertEqual((destination / DMG).read_bytes(), (selected / DMG).read_bytes())

    def test_publication_rejects_manifest_changed_after_archive_verification(self):
        stage = self.make_cohort('signed', '21', 'developer-id')
        manifest = stage / 'release-manifest.json'
        metadata = json.loads(manifest.read_text())
        manifest.write_text(json.dumps({**metadata, 'size_bytes': 0}))
        checksums = stage / 'SHA256SUMS'
        assets = [line.split('  ', 1)[1] for line in checksums.read_text().splitlines()]
        checksums.write_text(''.join(f'{digest(stage / asset)}  {asset}\n' for asset in assets))

        output = self.root / 'output'
        with self.assertRaisesRegex(ValueError, 'Release manifest differs'):
            publish_cohort(stage, output, 'developer-id', VERSION, '21')
        self.assertFalse(output.exists())

    def test_publication_rejects_a_cohort_verified_for_a_different_team(self):
        stage = self.make_cohort('signed', '21', 'developer-id', team_id='AAAAAAAAAA')
        output = self.root / 'output'
        with self.assertRaisesRegex(ValueError, 'verified signing team 2XAXFD3872'):
            publish_cohort(stage, output, 'developer-id', VERSION, '21')
        self.assertFalse(output.exists())

    def test_signed_publication_resume_preserves_the_verified_package_and_first_logs(self):
        stage = self.make_cohort('signed', '23', 'developer-id')
        output = self.root / 'output'
        evidence = Path(f'release-evidence-{VERSION}-23')
        logs = [evidence / name for name in ('gatekeeper.log', 'notarization.zip.stapler.log', f'{DMG}.notary.log')]
        for log in logs:
            (stage / log).write_text('Original accepted output\n')
        destination = publish_cohort(stage, output, 'developer-id', VERSION, '23')
        for log in logs:
            (stage / log).write_text('Regenerated verification output with different wording\n')
        self.assertEqual(publish_cohort(stage, output, 'developer-id', VERSION, '23', resume=True), destination)
        for log in logs:
            self.assertEqual((destination / log).read_text(), 'Original accepted output\n')

        for name in (Path(DMG), evidence / 'archive-verification.json', evidence / 'companion-input.json'):
            with self.subTest(published_path=name):
                file = destination / name
                original = file.read_bytes()
                file.write_bytes(b'changed verified data')
                try:
                    with self.assertRaisesRegex(ValueError, 'published package.*differs'):
                        publish_cohort(stage, output, 'developer-id', VERSION, '23', resume=True)
                    self.assertEqual(file.read_bytes(), b'changed verified data')
                finally:
                    file.write_bytes(original)

        (destination / logs[0]).unlink()
        with self.assertRaisesRegex(ValueError, 'published package.*differs'):
            publish_cohort(stage, output, 'developer-id', VERSION, '23', resume=True)

    def test_flat_adhoc_swap_retains_whole_previous_candidate_and_protects_other_files(self):
        output = self.root / 'qa'
        output.mkdir()
        first = self.make_cohort('first', '21', 'adhoc')
        second = self.make_cohort('second', '22', 'adhoc')
        self.assertEqual(publish_cohort(first, output, 'adhoc', VERSION, '21'), output)
        self.assertEqual(publish_cohort(second, output, 'adhoc', VERSION, '22'), output)
        prior, = self.root.glob('.qa.droidally-package-*/candidate')
        self.assertEqual((prior / 'SHA256SUMS').read_bytes(), (first / 'SHA256SUMS').read_bytes())
        self.assertEqual((output / 'SHA256SUMS').read_bytes(), (second / 'SHA256SUMS').read_bytes())

        spare = output / 'my-notes.txt'
        spare.write_text('existing data')
        self.assertEqual(publish_cohort(first, output, 'adhoc', VERSION, '21'), output / 'adhoc' / f'{VERSION}-21')
        self.assertEqual(spare.read_text(), 'existing data')
        (second / ZIP).write_text('changed after checksums')
        with self.assertRaisesRegex(ValueError, 'checksums'):
            publish_cohort(second, output, 'adhoc', VERSION, '22')
        (second / 'SHA256SUMS').write_text(''.join(f'{digest(second / item)}  {item}\n' for item in (DMG, ZIP)))
        with self.assertRaisesRegex(ValueError, 'verified app or delivery archives'):
            publish_cohort(second, output, 'adhoc', VERSION, '22')
        self.assertEqual((output / ZIP).read_text(), 'second')

    def make_app(self, folder, content, version):
        app = self.root / folder / APP_NAME
        contents = app / 'Contents'
        (contents / 'MacOS').mkdir(parents=True)
        (contents / 'Resources').mkdir()
        (contents / 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.sloopworks.droidally', 'CFBundleExecutable': 'DroidAlly',
            'CFBundlePackageType': 'APPL', 'CFBundleShortVersionString': version, 'CFBundleVersion': '21',
            'LSMinimumSystemVersion': '26.0', 'DroidAllySourceCommit': '1' * 40}))
        c_file = app.parent / 'deterministic.c'
        c_file.write_text('int main(void) { return 0; }\n')
        run(['/usr/bin/clang', '-arch', 'arm64', c_file, '-o', contents / 'MacOS/DroidAlly'])
        c_file.unlink()
        (contents / 'Resources/cohort.txt').write_text(content)
        normalize_app_permissions(app)
        run(['/bin/bash', '-c', 'umask 022; exec "$@"', 'sign-fixture',
             '/usr/bin/codesign', '--force', '--sign', '-', app])
        return app

    def make_permission_fixture(self):
        app = self.root / APP_NAME
        executable = app / 'Contents/MacOS/DroidAlly'
        info = app / 'Contents/Info.plist'
        mask = os.umask(0o077)
        try:
            executable.parent.mkdir(parents=True)
            executable.write_bytes(b'executable fixture')
            executable.chmod(0o700)
            info.write_bytes(b'plist fixture')
        finally:
            os.umask(mask)
        return app, executable, info

    def make_archives(self, app, version, *, applications_target='/Applications', extra_file=None):
        output = app.parent / 'archives'
        output.mkdir()
        staging = app.parent / 'volume'
        staging.mkdir()
        run(['/usr/bin/ditto', app, staging / APP_NAME])
        if applications_target is not None:
            (staging / 'Applications').symlink_to(applications_target)
        if extra_file is not None:
            (staging / extra_file).write_text('Unexpected disk-image root fixture.\n')
        dmg, archive = (output / f'DroidAlly-{version}-arm64.{kind}' for kind in ('dmg', 'zip'))
        run(['/usr/bin/hdiutil', 'create', '-srcfolder', staging, '-format', 'UDZO', dmg])
        run(['/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', app, archive])
        return dmg, archive

    def make_cohort(self, name, build, signing, *, team_id='2XAXFD3872'):
        stage = self.root / name
        (stage / APP_NAME).mkdir(parents=True)
        (stage / APP_NAME / 'fixture').write_text(name)
        evidence = stage / f'release-evidence-{VERSION}-{build}'
        evidence.mkdir()
        (evidence / 'fixture').write_text(name)
        assets = [DMG, ZIP]
        if signing == 'developer-id':
            assets += ['DroidAllyCompanion.apk', 'release-manifest.json', f'DroidAlly-{VERSION}-corresponding-source.tar.gz']
        for asset in assets:
            (stage / asset).write_text(name)
        signature = 'developer_id_notarized' if signing == 'developer-id' else 'ad_hoc_not_notarized'
        verification = {'version': VERSION, 'build': build, 'signing': signature,
                        'dmg_sha256': digest(stage / DMG), 'zip_sha256': digest(stage / ZIP)}
        if signing == 'developer-id':
            verification.update(source_commit='1' * 40, team_id=team_id)
            manifest = {field: verification[field] for field in ('version', 'build', 'signing', 'source_commit', 'team_id')}
            path = stage / 'release-manifest.json'
            path.write_text(json.dumps({**manifest, 'sha256': verification['dmg_sha256'],
                                        'size_bytes': (stage / DMG).stat().st_size}))
            verification['manifest_sha256'] = digest(path)
            embedded_apk = stage / APP_NAME / 'Contents/Resources/Companion/DroidAllyCompanion.apk'
            embedded_apk.parent.mkdir(parents=True)
            shutil.copy2(stage / 'DroidAllyCompanion.apk', embedded_apk)
            (evidence / 'companion-input.json').write_text(json.dumps({'apk_sha256': digest(embedded_apk)}))
            source = stage / f'DroidAlly-{VERSION}-corresponding-source.tar.gz'
        normalize_app_permissions(stage / APP_NAME)
        verification['app_inventory_sha256'] = inventory_digest(app_inventory(stage / APP_NAME))
        if signing == 'developer-id':
            (evidence / 'corresponding-source.json').write_text(json.dumps({
                'droidally_commit': '1' * 40, 'archive_sha256': digest(source),
                'app_payload_sha256': verification['app_inventory_sha256'],
            }))
        (evidence / 'archive-verification.json').write_text(json.dumps(verification))
        (stage / 'SHA256SUMS').write_text(''.join(f'{digest(stage / asset)}  {asset}\n' for asset in assets))
        return stage

    def test_publish_rechecks_checkpointed_source_receipt_before_copy(self):
        build = '42'
        stage = self.make_cohort('source-change', build, 'developer-id')
        receipt = stage / f'release-evidence-{VERSION}-{build}' / 'corresponding-source.json'
        archive = stage / f'DroidAlly-{VERSION}-corresponding-source.tar.gz'
        binding = {'archive_sha256': digest(archive), 'receipt_sha256': digest(receipt)}
        with receipt.open('a') as stream:
            stream.write('\n')
        destination = self.root / 'public'
        with self.assertRaisesRegex(ValueError, 'verification receipt changed before publication'):
            publish_cohort(stage, destination, 'developer-id', VERSION, build, resume=True, source_binding=binding)
        self.assertFalse(destination.exists())


if __name__ == '__main__':
    unittest.main()
