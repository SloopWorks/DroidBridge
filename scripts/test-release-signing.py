#!/usr/bin/env python3
"""Real local signature checks and hostile release-configuration regressions."""
import os
import fcntl
import json
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from release_artifacts import app_inventory, inventory_digest, normalize_app_permissions
from release_packaging import finish, resume_inputs
from release_signing import configuration, digest, main, notarize, preflight, recover_notary_submission, run, sign, source_revision, verify


PREFLIGHT_CONFIG = {
    'DROIDALLY_SIGNING_MODE': 'developer-id',
    'DROIDALLY_SIGNING_IDENTITY': '0' * 40,
    'DROIDALLY_DEVELOPMENT_TEAM': '2XAXFD3872',
    'DROIDALLY_NOTARY_PROFILE': 'fixture-profile',
}
IDENTITY_LISTING = '1) ' + ('0' * 40) + ' "Developer ID Application: Fixture (2XAXFD3872)"\n'
PROBE_DETAILS = ('TeamIdentifier=2XAXFD3872\nAuthority=Developer ID Application: Fixture (2XAXFD3872)\n'
                 'CodeDirectory v=20500 size=300 flags=0x10000(runtime) hashes=4+2\n')


class ReleaseSigningTests(unittest.TestCase):
    def test_source_identity_requires_a_committed_candidate(self):
        with tempfile.TemporaryDirectory(prefix='droidally-source-identity-') as directory:
            root = Path(directory)
            run(['/usr/bin/git', '-C', root, 'init', '-q'])
            source = root / 'source.swift'
            source.write_text('// exact candidate\n')
            run(['/usr/bin/git', '-C', root, 'add', 'source.swift'])
            run(['/usr/bin/git', '-C', root, '-c', 'user.name=DroidAlly Test',
                 '-c', 'user.email=test@example.invalid', '-c', 'commit.gpgsign=false',
                 '-c', 'core.hooksPath=/dev/null', 'commit', '-qm', 'Candidate'])
            expected = run(['/usr/bin/git', '-C', root, 'rev-parse', 'HEAD']).strip()
            (root / 'verification').mkdir()
            (root / 'verification' / 'test.log').write_text('Evidence is not source\n')
            self.assertEqual(source_revision(root), expected)
            source.write_text('// changed after candidate freeze\n')
            with self.assertRaisesRegex(ValueError, 'committed source'):
                source_revision(root)
            source.write_text('// exact candidate\n')
            (root / 'untracked.swift').write_text('// omitted source\n')
            with self.assertRaisesRegex(ValueError, 'committed source'):
                source_revision(root)

    def test_release_cannot_fall_back_to_development_identity(self):
        for values in [
            {'DROIDALLY_SIGNING_MODE': 'release'},
            {'DROIDALLY_SIGNING_MODE': 'developer-id'},
            {'DROIDALLY_SIGNING_MODE': 'developer-id', 'DROIDALLY_SIGNING_IDENTITY': '-'},
            {'DROIDALLY_SIGNING_MODE': 'developer-id', 'DROIDALLY_SIGNING_IDENTITY': 'a' * 40,
             'DROIDALLY_DEVELOPMENT_TEAM': '2XAXFD3872', 'DROIDALLY_NOTARY_PROFILE': '../unsafe'},
        ]:
            with self.subTest(values=values), self.assertRaises(ValueError):
                configuration(values)
        config = configuration({'DROIDALLY_SIGNING_MODE': 'developer-id',
            'DROIDALLY_SIGNING_IDENTITY': '0' * 40, 'DROIDALLY_DEVELOPMENT_TEAM': '2XAXFD3872',
            'DROIDALLY_NOTARY_PROFILE': 'not-a-real-release-profile'})
        with patch('release_signing.run', return_value='  0 valid identities found\n') as listing, \
                self.assertRaisesRegex(ValueError, 'identity/private key'):
            preflight(config)
        listing.assert_called_once_with(['/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning'])

    def test_public_release_requires_the_team_trusted_by_both_clients(self):
        with self.assertRaisesRegex(ValueError, '2XAXFD3872'):
            configuration({'DROIDALLY_SIGNING_MODE': 'developer-id',
                           'DROIDALLY_SIGNING_IDENTITY': '0' * 40,
                           'DROIDALLY_DEVELOPMENT_TEAM': 'AAAAAAAAAA',
                           'DROIDALLY_NOTARY_PROFILE': 'not-a-real-release-profile'})

    def test_identity_lookup_errors_name_the_keychain_recovery_step(self):
        for failure in [subprocess.CalledProcessError(1, ['/usr/bin/security']),
                        subprocess.TimeoutExpired(['/usr/bin/security'], 90)]:
            with self.subTest(failure=type(failure)), patch('release_signing.run', side_effect=failure) as command:
                with self.assertRaisesRegex(ValueError, r'Developer ID lookup .*unlock the login Keychain'):
                    preflight(configuration(PREFLIGHT_CONFIG))
                command.assert_called_once()

    def test_signing_only_preflight_accepts_no_notary_profile_and_probes_the_identity(self):
        signing = {key: value for key, value in PREFLIGHT_CONFIG.items() if key != 'DROIDALLY_NOTARY_PROFILE'}
        with self.assertRaisesRegex(ValueError, 'DROIDALLY_NOTARY_PROFILE'):
            configuration(signing)
        result = StringIO()
        with (patch.dict(os.environ, signing, clear=True),
              patch('sys.argv', ['release_signing.py', 'preflight-signing']),
              patch('release_signing.run', return_value=IDENTITY_LISTING) as commands,
              patch('release_signing.verify_signing_access') as probe,
              redirect_stdout(result)):
            main()
        commands.assert_called_once_with(['/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning'])
        probe.assert_called_once_with(configuration(signing, require_notary=False))
        self.assertIn('Developer ID signed and verified a local probe', result.getvalue())
        with self.assertRaisesRegex(ValueError, 'DROIDALLY_NOTARY_PROFILE'):
            notarize(Path('/fixture/upload'), Path('/fixture/app'), Path('/fixture/evidence'),
                     configuration(signing, require_notary=False))

    def test_profile_failure_explains_recovery_without_revealing_command_output(self):
        output = 'fixture private diagnostic text'
        failure = subprocess.CalledProcessError(1, ['/usr/bin/xcrun'], output=output)
        with patch('release_signing.run', side_effect=[IDENTITY_LISTING, failure]) as commands, \
                patch('release_signing.verify_signing_access'):
            with self.assertRaisesRegex(ValueError, 'check the profile named by DROIDALLY_NOTARY_PROFILE') as error:
                preflight(configuration(PREFLIGHT_CONFIG))
        self.assertEqual(commands.call_count, 2)
        self.assertNotIn(output, str(error.exception))
        self.assertNotIn(PREFLIGHT_CONFIG['DROIDALLY_NOTARY_PROFILE'], str(error.exception))

    def test_notarization_history_timeout_names_service_access(self):
        failure = subprocess.TimeoutExpired(['/usr/bin/xcrun'], 45)
        with patch('release_signing.run', side_effect=[IDENTITY_LISTING, failure]), \
                patch('release_signing.verify_signing_access'):
            with self.assertRaisesRegex(ValueError, 'history check timed out.*access to Apple'):
                preflight(configuration(PREFLIGHT_CONFIG))

    def test_preflight_signs_and_verifies_a_disposable_probe_before_history(self):
        executable = Path('/usr/bin/true')
        original = digest(executable)
        stages = []
        probe = None

        def command(argv, timeout=90):
            nonlocal probe
            if argv[0] == '/usr/bin/security':
                stages.append('identity')
                return IDENTITY_LISTING
            if argv[0] == '/usr/bin/xcrun':
                stages.append('history')
                self.assertEqual(argv[1:5], ['notarytool', 'history', '--keychain-profile', 'fixture-profile'])
                self.assertFalse(probe.exists())
                return '{"history": []}'
            self.assertEqual(argv[0], '/usr/bin/codesign')
            if argv[1] == '--force':
                stages.append('sign')
                self.assertEqual(argv[2:-1], ['--sign', '0' * 40, '--timestamp=none', '--options',
                                                'runtime', '--identifier', 'com.sloopworks.droidally.signing-probe'])
                self.assertEqual(timeout, 15)
                probe = argv[-1]
                self.assertNotEqual(probe, executable)
                self.assertEqual(digest(probe), original)
                return ''
            self.assertEqual(argv[-1], probe)
            if argv[1] == '--verify':
                stages.append('verify')
                self.assertIn('--strict', argv)
                self.assertIn('certificate leaf[subject.OU] = "2XAXFD3872"', argv[3])
                return ''
            self.assertEqual(argv[1:3], ['-d', '--verbose=4'])
            stages.append('signature')
            return PROBE_DETAILS

        output = StringIO()
        with patch.dict(os.environ, PREFLIGHT_CONFIG, clear=True), patch('sys.argv', ['release_signing.py', 'preflight']), \
                patch('release_signing.run', side_effect=command), redirect_stdout(output):
            main()
        self.assertEqual(stages, ['identity', 'sign', 'verify', 'signature', 'history'])
        self.assertEqual(digest(executable), original)
        self.assertIn('Developer ID signed and verified a local probe', output.getvalue())
        self.assertIn('submission history is accessible', output.getvalue())

    def test_signing_error_or_timeout_stops_preflight_and_removes_the_probe(self):
        diagnostic = 'fixture private signing output'
        for failure in [subprocess.CalledProcessError(1, ['/usr/bin/codesign'], output=diagnostic),
                        subprocess.TimeoutExpired(['/usr/bin/codesign'], 15, output=diagnostic)]:
            with self.subTest(failure=type(failure)), \
                    patch('release_signing.run', side_effect=[IDENTITY_LISTING, failure]) as commands:
                with self.assertRaisesRegex(ValueError, r'signing probe .*Unlock the login Keychain') as error:
                    preflight(configuration(PREFLIGHT_CONFIG))
                self.assertNotIn(diagnostic, str(error.exception))
                self.assertEqual(commands.call_count, 2)
                self.assertFalse(commands.call_args.args[0][-1].parent.exists())

    def test_wrong_signing_team_stops_preflight_before_notary_history(self):
        wrong_team = PROBE_DETAILS.replace('2XAXFD3872', 'AAAAAAAAAA')
        with patch('release_signing.run', side_effect=[IDENTITY_LISTING, '', '', wrong_team]) as commands:
            with self.assertRaisesRegex(ValueError, 'signing probe failed'):
                preflight(configuration(PREFLIGHT_CONFIG))
        self.assertEqual(commands.call_count, 4)

    def test_release_verification_still_requires_a_secure_timestamp(self):
        with patch('release_signing.run', side_effect=['', PROBE_DETAILS]):
            with self.assertRaisesRegex(ValueError, 'missing a secure timestamp'):
                verify('/fixture/release', '2XAXFD3872')

    def test_hardened_runtime_can_share_flags_with_other_options(self):
        details = PROBE_DETAILS.replace('0x10000(runtime)', '0x12000(library-validation,runtime)')
        signature = details + 'Timestamp=Dec 1, 2026 at 12:00:00 AM\n'
        with patch('release_signing.run', side_effect=['', signature]):
            self.assertTrue(verify('/fixture/release', '2XAXFD3872')['hardened_runtime'])
        signature = signature.replace('0x12000(library-validation,runtime)', '0x2000(library-validation)')
        with patch('release_signing.run', side_effect=['', signature]):
            with self.assertRaisesRegex(ValueError, 'missing hardened runtime'):
                verify('/fixture/release', '2XAXFD3872')

    def test_real_adhoc_code_is_not_a_developer_id_release(self):
        with tempfile.TemporaryDirectory(prefix='droidally-signing-test-') as directory:
            root = Path(directory)
            source, executable = root / 'main.c', root / 'probe'
            source.write_text('int main(void) { return 0; }\n')
            run(['/usr/bin/clang', source, '-o', executable])
            sign(executable, configuration({}))
            run(['/usr/bin/codesign', '--verify', '--strict', executable])
            with self.assertRaises((ValueError, subprocess.CalledProcessError)):
                verify(executable, 'AAAAAAAAAA')

    def test_package_fails_before_output_on_missing_release_credentials(self):
        with tempfile.TemporaryDirectory(prefix='droidally-package-refusal-') as directory:
            output = Path(directory) / 'candidate'
            env = {k: v for k, v in os.environ.items() if not k.startswith('DROIDALLY_')}
            env.update(DROIDALLY_SIGNING_MODE='developer-id', DROIDALLY_OUTPUT_DIR=str(output))
            result = subprocess.run(['/bin/bash', str(Path(__file__).with_name('package.sh'))],
                env=env, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('certificate SHA-1 fingerprint', result.stderr)
            self.assertFalse(output.exists())


class NotarizationRecoveryTests(unittest.TestCase):
    submission = '4024ead8-ab6c-4831-8ab9-6b22b4f4ae37'

    def setUp(self):
        storage = tempfile.TemporaryDirectory(prefix='droidally-notary-unit-')
        self.addCleanup(storage.cleanup)
        root = Path(storage.name).resolve()
        self.archive = root / 'candidate.dmg'
        self.archive.write_bytes(b'exact signed fixture')
        self.evidence = root / 'evidence'
        self.journal = self.evidence / 'candidate.dmg.notary-submission.json'
        self.config = configuration(PREFLIGHT_CONFIG)

    def response(self, status=None, submission=None):
        data = {'id': submission or self.submission}
        if status is not None:
            data['status'] = status
        return subprocess.CompletedProcess([], 0, stdout=json.dumps(data), stderr='')

    def test_wait_timeout_resumes_exact_submission_without_a_second_upload(self):
        def first_attempt(command, **options):
            state = json.loads(self.journal.read_text())
            if command[2] == 'submit':
                self.assertNotIn('--wait', command)
                self.assertIsNone(state['submission_id'])
                self.assertEqual(state['archive_sha256'], digest(self.archive))
                return self.response()
            self.assertEqual(command[2:4], ['wait', self.submission])
            self.assertEqual(state['submission_id'], self.submission)
            raise subprocess.TimeoutExpired(command, options['timeout'], stderr=b'fixture timeout')

        with (patch('release_signing.subprocess.run', side_effect=first_attempt) as tool,
              patch('release_signing.run') as staple):
            with self.assertRaisesRegex(ValueError, r'Rerun notarize with the same staged artifact'):
                notarize(self.archive, self.archive, self.evidence, self.config)
            self.assertEqual(tool.call_count, 2)
            staple.assert_not_called()
        self.assertIn('fixture timeout', (self.evidence / 'candidate.dmg.notary.log').read_text())
        with (patch('release_signing.subprocess.run', return_value=self.response('Accepted')) as tool,
              patch('release_signing.run', return_value='validated') as staple):
            notarize(self.archive, self.archive, self.evidence, self.config)
            self.assertEqual(tool.call_args.args[0][2:4], ['wait', self.submission])
            self.assertEqual(tool.call_count, 1)
            self.assertEqual([call.args[0][2] for call in staple.call_args_list], ['staple', 'validate'])

    def test_indeterminate_upload_requires_history_review(self):
        failure = subprocess.TimeoutExpired(['notarytool', 'submit'], 300)
        with (patch('release_signing.subprocess.run', side_effect=failure) as tool,
              patch('release_signing.run') as staple):
            for _ in range(2):
                with self.assertRaisesRegex(ValueError, 'No submission ID was confirmed.*history'):
                    notarize(self.archive, self.archive, self.evidence, self.config)
            tool.assert_called_once()
            staple.assert_not_called()

    def interrupted_delivery(self):
        delivery = self.archive.with_name('delivery.dmg')
        delivery.write_bytes(self.archive.read_bytes())
        with (patch('release_signing.subprocess.run', side_effect=subprocess.TimeoutExpired([], 300)) as tool,
              patch('release_signing.run') as staple):
            with self.assertRaisesRegex(ValueError, 'No submission ID was confirmed'):
                notarize(self.archive, delivery, self.evidence, self.config)
            tool.assert_called_once()
            self.assertEqual(tool.call_args.args[0][2], 'submit')
            staple.assert_not_called()
        return delivery

    def apple_log(self, payload, argv, **_):
        self.assertEqual(argv[:-1], ['/usr/bin/xcrun', 'notarytool', 'log', self.submission,
                                     '--keychain-profile', self.config['profile']])
        Path(argv[-1]).write_text(json.dumps(payload))

    def test_lost_submission_recovers_from_exact_accepted_log_then_resumes_without_submit(self):
        delivery = self.interrupted_delivery()
        payload = {'jobId': self.submission.upper(), 'sha256': digest(self.archive).upper(), 'status': 'Accepted'}
        original_state = json.loads(self.journal.read_bytes())
        with (patch('release_signing.run', side_effect=lambda argv, **kw: self.apple_log(payload, argv, **kw)) as log,
              patch('release_signing.subprocess.run') as tool):
            self.assertEqual(recover_notary_submission(self.archive, delivery, self.evidence, self.config,
                                                       self.submission.upper()), self.submission)
            log.assert_called_once()
            tool.assert_not_called()
        self.assertEqual(json.loads(self.journal.read_bytes()), {**original_state, 'submission_id': self.submission})
        self.assertEqual(json.loads((self.evidence / 'candidate.dmg.notary-recovery.json').read_bytes()), payload)
        with (patch('release_signing.subprocess.run', return_value=self.response('Accepted')) as tool,
              patch('release_signing.run', return_value='validated') as staple):
            notarize(self.archive, delivery, self.evidence, self.config)
            tool.assert_called_once()
            self.assertEqual(tool.call_args.args[0][2:4], ['wait', self.submission])
            self.assertEqual([call.args[0][2] for call in staple.call_args_list], ['staple', 'validate'])

    def test_mismatched_or_unaccepted_log_preserves_unknown_submission(self):
        delivery = self.interrupted_delivery()
        state = self.journal.read_bytes()
        accepted = {'jobId': self.submission, 'sha256': digest(self.archive), 'status': 'Accepted'}
        for override, reason in [({'jobId': '0' * 8 + self.submission[8:]}, 'requested submission UUID'),
                                 ({'sha256': '0' * 64}, 'exact retained upload SHA-256'),
                                 ({'sha256': None}, 'exact retained upload SHA-256'),
                                 ({'status': 'In Progress'}, 'has not accepted')]:
            with (self.subTest(override=override),
                  patch('release_signing.run', side_effect=lambda argv, **kw: self.apple_log({**accepted, **override}, argv, **kw)) as log,
                  patch('release_signing.subprocess.run') as tool):
                with self.assertRaisesRegex(ValueError, reason):
                    recover_notary_submission(self.archive, delivery, self.evidence, self.config, self.submission)
                log.assert_called_once()
                tool.assert_not_called()
                self.assertEqual(self.journal.read_bytes(), state)
                self.assertFalse((self.evidence / 'candidate.dmg.notary-recovery.json').exists())

    def test_recovery_rejects_missing_or_wrong_stage_and_lane_before_log(self):
        delivery = self.interrupted_delivery()
        original = self.journal.read_bytes()
        state = json.loads(original)
        other_target = delivery.with_name('another.dmg')
        other_target.write_bytes(delivery.read_bytes())
        with patch('release_signing.run') as log, patch('release_signing.subprocess.run') as tool:
            for target, config, uuid, reason in [
                    (delivery, self.config, 'not-a-uuid', 'exact notarization submission UUID'),
                    (delivery, {'mode': 'adhoc'}, self.submission, 'explicit developer-id mode'),
                    (other_target, self.config, self.submission, 'different archive, target or team'),
                    (delivery.parent, self.config, self.submission, 'original notarization upload')]:
                with self.subTest(reason=reason), self.assertRaisesRegex(ValueError, reason):
                    recover_notary_submission(self.archive, target, self.evidence, config, uuid)
                self.assertEqual(self.journal.read_bytes(), original)
            self.journal.unlink()
            with self.assertRaisesRegex(ValueError, 'No unresolved notarization journal'):
                recover_notary_submission(self.archive, delivery, self.evidence, self.config, self.submission)
            self.assertFalse(self.journal.exists())
            del state['submission_id']
            self.journal.write_text(json.dumps(state))
            incomplete = self.journal.read_bytes()
            with self.assertRaisesRegex(ValueError, 'journal is incomplete'):
                recover_notary_submission(self.archive, delivery, self.evidence, self.config, self.submission)
            self.assertEqual(self.journal.read_bytes(), incomplete)
            log.assert_not_called()
            tool.assert_not_called()

    def test_new_bytes_cannot_inherit_existing_submission(self):
        with patch('release_signing.subprocess.run',
                   side_effect=[self.response(), self.response('In Progress')]):
            with self.assertRaisesRegex(ValueError, 'Apple has not accepted'):
                notarize(self.archive, self.archive, self.evidence, self.config)
        self.archive.write_bytes(b'different staged archive')
        with patch('release_signing.subprocess.run') as tool:
            with self.assertRaisesRegex(ValueError, 'different archive, target or team'):
                notarize(self.archive, self.archive, self.evidence, self.config)
            tool.assert_not_called()

    def test_accepted_response_must_match_the_saved_id(self):
        other = '2e8e1559-b591-4e2a-8906-fda1b1d0b662'
        with (patch('release_signing.subprocess.run',
                    side_effect=[self.response(), self.response('Accepted', other)]),
              patch('release_signing.run') as staple):
            with self.assertRaisesRegex(ValueError, 'did not identify the saved submission'):
                notarize(self.archive, self.archive, self.evidence, self.config)
            staple.assert_not_called()

    def test_interrupted_validation_runs_only_validation_for_the_stapled_bytes(self):
        def staple_then_interrupt(command, **options):
            if command[2] == 'staple':
                self.archive.write_bytes(b'exact signed fixture and staple')
                return 'stapled'
            raise subprocess.TimeoutExpired(command, 90)

        with (patch('release_signing.subprocess.run', side_effect=[self.response(), self.response('Accepted')]),
              patch('release_signing.run', side_effect=staple_then_interrupt)):
            with self.assertRaises(subprocess.TimeoutExpired):
                notarize(self.archive, self.archive, self.evidence, self.config)
        with (patch('release_signing.subprocess.run') as tool,
              patch('release_signing.run', return_value='validated') as staple):
            notarize(self.archive, self.archive, self.evidence, self.config)
            tool.assert_not_called()
            staple.assert_called_once_with(['/usr/bin/xcrun', 'stapler', 'validate', self.archive])

    def test_parallel_invocation_refuses_instead_of_uploading_or_stapling(self):
        self.evidence.mkdir()
        with ((self.evidence / 'candidate.dmg.notary.lock').open('ab') as lock,
              patch('release_signing.subprocess.run') as tool):
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(ValueError, 'already running'):
                notarize(self.archive, self.archive, self.evidence, self.config)
            tool.assert_not_called()

    def test_resumes_an_unstapled_delivery_copy_using_the_accepted_upload(self):
        delivery = self.archive.with_name('delivery.dmg')
        original = self.archive.read_bytes()
        delivery.write_bytes(original)

        def ticket(command):
            self.assertEqual(command[-1], delivery)
            if command[2] == 'staple':
                delivery.write_bytes(original + b' ticket')
            elif delivery.read_bytes() == original:
                raise subprocess.CalledProcessError(1, command)
            return 'validated'

        with (patch('release_signing.subprocess.run', side_effect=[self.response(), self.response('Accepted')]),
              patch('release_signing.run', side_effect=ticket)):
            notarize(self.archive, delivery, self.evidence, self.config)
        delivery.write_bytes(original)
        with (patch('release_signing.subprocess.run', return_value=self.response('Accepted')) as tool,
              patch('release_signing.run', side_effect=ticket) as stapler):
            notarize(self.archive, delivery, self.evidence, self.config)
            tool.assert_called_once()
            self.assertEqual(tool.call_args.args[0][2:4], ['wait', self.submission])
            self.assertEqual([call.args[0][2] for call in stapler.call_args_list], ['validate', 'staple', 'validate'])
        self.assertEqual(self.archive.read_bytes(), original)
        self.assertEqual(delivery.read_bytes(), original + b' ticket')


class PackagingResumeTests(unittest.TestCase):
    def setUp(self):
        storage = tempfile.TemporaryDirectory(prefix='droidally-package-resume-')
        self.addCleanup(storage.cleanup)
        self.root = Path(storage.name).resolve()
        self.stage = self.root / '.build' / 'droidally-package.fixture'
        self.version, self.build = '0.2.1', '944'
        self.cohort = self.stage / 'cohort'
        self.evidence = self.cohort / f'release-evidence-{self.version}-{self.build}'
        self.app = self.cohort / 'DroidAlly.app'
        self.app.joinpath('Contents').mkdir(parents=True)
        self.evidence.mkdir()
        self.source = 'b' * 40
        self.app.joinpath('Contents', 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundleShortVersionString': self.version, 'CFBundleVersion': self.build,
            'DroidAllySourceCommit': self.source,
        }))
        self.resource = self.app / 'Contents' / 'Resources' / 'receipt.txt'
        self.resource.parent.mkdir()
        self.resource.write_bytes(b'original')
        embedded = self.resource.parent / 'Companion' / 'DroidAllyCompanion.apk'
        embedded.parent.mkdir()
        embedded.write_bytes(b'DroidAllyCompanion.apk')
        normalize_app_permissions(self.app)
        self.app_upload = self.stage / 'notarization.zip'
        run(['/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', self.app, self.app_upload])
        self.ticket = self.app / 'Contents' / 'CodeResources'
        self.dmg_name = f'DroidAlly-{self.version}-arm64.dmg'
        self.dmg = self.cohort / self.dmg_name
        self.output = self.root / 'release'
        self.inputs = dict(version=self.version, build=self.build, output=str(self.output),
                           adb='/fixture/adb', source_commit=self.source)
        self.config = configuration(PREFLIGHT_CONFIG)
        for name in ('DroidAllyCompanion.apk', f'DroidAlly-{self.version}-corresponding-source.tar.gz'):
            (self.cohort / name).write_bytes(name.encode())
        self.source_archive = self.cohort / f'DroidAlly-{self.version}-corresponding-source.tar.gz'
        self.source_receipt = self.evidence / 'corresponding-source.json'
        self.verified_source = {'droidally_commit': self.source, 'archive_sha256': digest(self.source_archive),
                                'app_payload_sha256': inventory_digest(app_inventory(self.app))}
        self.source_receipt.write_text(json.dumps(self.verified_source))
        self.source_verifications = 0
        source_tools = patch('release_packaging.run', side_effect=self.verify_sources)
        source_tools.start()
        self.addCleanup(source_tools.stop)

    def verify_sources(self, argv, **_):
        self.assertEqual(Path(argv[1]).name, 'verify-companion-source-archive.py')
        self.assertEqual(argv[argv.index('--app') + 1], self.app)
        self.assertEqual(argv[argv.index('--archive') + 1], self.source_archive)
        self.source_verifications += 1
        Path(argv[argv.index('--output') + 1]).write_text(json.dumps(self.verified_source))
        return ''

    def test_prepare_signed_stops_at_a_verified_private_resume_checkpoint(self):
        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.verify') as verify_app,
              patch('release_packaging.notarize', side_effect=ValueError('fixture stopped')) as notary,
              patch('release_packaging.create_dmg') as create_image,
              patch('release_packaging.publish_cohort') as publish):
            self.assertIsNone(finish(self.root, self.stage, self.inputs, {**self.config, 'profile': ''},
                                     prepare_signed=True))
            verify_app.assert_called_once_with(self.app, self.config['team'])
            notary.assert_not_called()
            create_image.assert_not_called()
            publish.assert_not_called()
            self.assertFalse(self.output.exists())
            self.assertFalse(self.ticket.exists())
            record = resume_inputs(self.stage, self.config)
            self.assertEqual(record['app_upload_sha256'], digest(self.app_upload))
            self.assertEqual(record['source_binding']['archive_sha256'], digest(self.source_archive))
            with self.assertRaisesRegex(ValueError, 'fixture stopped'):
                finish(self.root, self.stage, record, self.config, resuming=True)
            notary.assert_called_once_with(self.app_upload, self.app, self.evidence, self.config)
            self.assertEqual(self.source_verifications, 1)

    def test_resume_rejects_change_to_the_standalone_companion_before_apple_submission(self):
        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.verify'), patch('release_packaging.notarize') as notary):
            finish(self.root, self.stage, self.inputs, self.config, prepare_signed=True)
            apk = self.cohort / 'DroidAllyCompanion.apk'
            apk.write_bytes(b'x' * apk.stat().st_size)
            with self.assertRaisesRegex(ValueError, 'standalone companion APK differs'):
                finish(self.root, self.stage, resume_inputs(self.stage, self.config), self.config, resuming=True)
            notary.assert_not_called()

    def test_finish_reuses_submissions_and_continues_after_staple_interruption(self):
        app_id = '4024ead8-ab6c-4831-8ab9-6b22b4f4ae37'
        dmg_id = '2e8e1559-b591-4e2a-8906-fda1b1d0b662'
        submits, waits = {}, []
        image_builds, signed = [], []
        staple_attempts = []

        def tool(command, **options):
            program, *arguments = command
            if program == '/usr/bin/ditto':
                source, destination = map(Path, arguments[-2:])
                if '-c' in arguments:
                    destination.write_bytes(self.ticket.read_bytes())
                elif source.is_dir():
                    shutil.copytree(source, destination)
                else:
                    shutil.copyfile(source, destination)
            elif program == '/usr/bin/hdiutil':
                image_builds.append(command)
                self.assertTrue((Path(arguments[arguments.index('-srcfolder') + 1]) / 'Applications').is_symlink())
                Path(arguments[-1]).write_bytes(b'fixture image')
            elif program == '/usr/sbin/spctl':
                return 'fixture accepted'
            elif Path(arguments[0]).name == 'verify-companion-source-archive.py':
                return self.verify_sources(command)
            elif Path(arguments[0]).name == 'create-release-manifest.py':
                self.assertIn('--require-notarized', arguments)
                Path(arguments[arguments.index('--output') + 1]).write_text('fixture verified manifest')
                Path(arguments[arguments.index('--evidence') + 1]).write_text(json.dumps({
                    'app_inventory_sha256': inventory_digest(app_inventory(self.app)),
                }))
            else:
                self.fail(f'Unexpected packaging tool: {command}')
            return ''

        def sign_image(path, config, *, disk_image=False):
            self.assertTrue(disk_image)
            signed.append(path)
            path.write_bytes(b'signed fixture image')

        def apple(command, log, timeout, failure):
            if command[2] == 'submit':
                archive = Path(command[3])
                self.assertNotIn(archive.name, submits, 'The exact artifact was resubmitted')
                submission = app_id if archive == self.app_upload else dmg_id
                submits[archive.name] = (submission, digest(archive))
                return {'id': submission}
            self.assertEqual(command[2], 'wait')
            submission = command[3]
            waits.append(submission)
            if waits.count(submission) == 1:
                raise ValueError(failure)
            return {'id': submission, 'status': 'Accepted'}

        def stapler(command):
            target = command[-1]
            if command[2] == 'staple':
                staple_attempts.append(target)
                if target == self.app:
                    self.ticket.write_bytes(b'fixture app ticket')
                else:
                    target.write_bytes(b'stapled fixture image')
                    if staple_attempts.count(target) == 1:
                        raise subprocess.TimeoutExpired(command, 90)
            else:
                self.assertEqual(command[2], 'validate')
                self.assertTrue(self.ticket.is_file() if target == self.app else
                                target.read_bytes() == b'stapled fixture image')
            return 'fixture ticket validated'

        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.verify'),
              patch('release_packaging.run', side_effect=tool),
              patch('release_packaging.sign', side_effect=sign_image),
              patch('release_signing._notary_output', side_effect=apple),
              patch('release_signing.run', side_effect=stapler),
              patch('release_packaging.publish_cohort', return_value=self.output) as publish):
            with self.assertRaisesRegex(ValueError, app_id):
                finish(self.root, self.stage, self.inputs, self.config)
            for error, message in [(ValueError, dmg_id), (subprocess.TimeoutExpired, 'timed out')]:
                with self.assertRaisesRegex(error, message):
                    finish(self.root, self.stage, resume_inputs(self.stage, self.config), self.config, resuming=True)
            result = finish(self.root, self.stage, resume_inputs(self.stage, self.config), self.config, resuming=True)
        self.assertEqual(result, self.output)
        publish.assert_called_once_with(self.cohort, self.output, 'developer-id', self.version, self.build, resume=True,
                                        source_binding={'archive_sha256': digest(self.source_archive),
                                                        'receipt_sha256': digest(self.source_receipt)})
        self.assertEqual(self.source_verifications, 1)
        self.assertEqual(len(image_builds), 1)
        self.assertEqual(len(signed), 1)
        self.assertEqual(staple_attempts, [self.app, self.dmg, self.dmg])
        self.assertEqual(waits, [app_id, app_id, dmg_id, dmg_id, dmg_id])
        self.assertEqual(submits['notarization.zip'], (app_id, digest(self.app_upload)))
        self.assertEqual(submits[self.dmg_name], (dmg_id, digest(self.stage / self.dmg_name)))
        self.assertEqual((self.stage / self.dmg_name).read_bytes(), b'signed fixture image')
        self.assertEqual(self.dmg.read_bytes(), b'stapled fixture image')

    def test_resume_rejects_changed_upload_and_different_signing_identity(self):
        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.notarize', side_effect=ValueError('fixture stopped'))):
            with self.assertRaisesRegex(ValueError, 'fixture stopped'):
                finish(self.root, self.stage, self.inputs, self.config)
        different = {**self.config, 'identity': 'f' * 40}
        with self.assertRaisesRegex(ValueError, 'different signing identity'):
            resume_inputs(self.stage, different)
        self.app_upload.write_bytes(b'other app upload')
        with self.assertRaisesRegex(ValueError, 'archive changed'):
            resume_inputs(self.stage, self.config)

    def test_recovery_checks_existing_signed_stage_and_only_fetches_selected_upload(self):
        submission = NotarizationRecoveryTests.submission
        with (patch('release_packaging.source_revision', return_value=self.source) as revision,
              patch('release_packaging.verify') as verify_app,
              patch('release_packaging.notarize', side_effect=ValueError('fixture stopped')) as notary,
              patch('release_packaging.recover_notary_submission', return_value=submission) as recover,
              patch('release_packaging.publish_cohort') as publish):
            with self.assertRaisesRegex(ValueError, 'fixture stopped'):
                finish(self.root, self.stage, self.inputs, self.config)
            notary.reset_mock()
            inputs = resume_inputs(self.stage, self.config)
            for config, resuming, kind in [(self.config, False, 'app'), ({'mode': 'adhoc'}, True, 'app'),
                                          (self.config, True, 'zip')]:
                with self.subTest(config=config, resuming=resuming, kind=kind), self.assertRaisesRegex(ValueError, 'Developer ID resume stage'):
                    finish(self.root, self.stage, inputs, config, resuming=resuming, recovery=(kind, submission))
            revision.return_value = 'c' * 40
            with self.assertRaisesRegex(ValueError, 'committed source revision'):
                finish(self.root, self.stage, inputs, self.config, resuming=True, recovery=('app', submission))
            recover.assert_not_called()
            verify_app.assert_not_called()
            revision.return_value = self.source
            for kind, archive, target in [('app', self.app_upload, self.app), ('dmg', self.stage / self.dmg_name, self.dmg)]:
                with self.subTest(kind=kind), redirect_stdout(StringIO()) as printed:
                    self.assertIsNone(finish(self.root, self.stage, inputs, self.config, resuming=True,
                                             recovery=(kind, submission)))
                    self.assertIn(f'Recovered submission {submission}', printed.getvalue())
                    recover.assert_called_once_with(archive, target, self.evidence, self.config, submission)
                    recover.reset_mock()
            verify_app.assert_called_with(self.app, self.config['team'])
            self.assertEqual(verify_app.call_count, 2)
            notary.assert_not_called()
            publish.assert_not_called()
        self.assertEqual(resume_inputs(self.stage, self.config), inputs)

    def test_fresh_and_resumed_packaging_refuse_same_size_signed_app_drift(self):
        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.notarize', side_effect=ValueError('fixture stopped')) as notary,
              patch('release_packaging.verify') as verify_app):
            self.resource.write_bytes(b'altered!')
            with self.assertRaisesRegex(ValueError, 'different bytes.*Restore the original signed app'):
                finish(self.root, self.stage, self.inputs, self.config)
            notary.assert_not_called()
            self.resource.write_bytes(b'original')
            with self.assertRaisesRegex(ValueError, 'fixture stopped'):
                finish(self.root, self.stage, self.inputs, self.config)
            self.resource.write_bytes(b'altered!')
            with self.assertRaisesRegex(ValueError, 'different bytes.*Restore the original signed app'):
                finish(self.root, self.stage, resume_inputs(self.stage, self.config), self.config, resuming=True)
            notary.assert_called_once()
            verify_app.assert_not_called()

    def test_change_during_stapling_is_refused_before_building_delivery(self):
        def mutate(*_):
            self.resource.write_bytes(b'altered!')

        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.notarize', side_effect=mutate),
              patch('release_packaging.archive_app') as archive):
            with self.assertRaisesRegex(ValueError, 'changed while stapling'):
                finish(self.root, self.stage, self.inputs, self.config)
            archive.assert_not_called()

    def test_missing_retained_upload_explains_recovery(self):
        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.notarize', side_effect=ValueError('fixture stopped'))):
            with self.assertRaisesRegex(ValueError, 'fixture stopped'):
                finish(self.root, self.stage, self.inputs, self.config)
        self.app_upload.unlink()
        with self.assertRaisesRegex(ValueError, 'ZIP is missing.*prepare a new candidate'):
            resume_inputs(self.stage, self.config)

    def test_archive_receipt_must_match_the_post_staple_app_before_publication(self):
        (self.cohort / self.dmg_name).write_bytes(b'fixture image')

        def tool(argv, **_):
            if Path(argv[1]).name == 'verify-companion-source-archive.py':
                return self.verify_sources(argv)
            if '--evidence' in argv:
                receipt = Path(argv[argv.index('--evidence') + 1])
                receipt.write_text(json.dumps({'app_inventory_sha256': '0' * 64}))
            return ''

        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.notarize'), patch('release_packaging.archive_app'),
              patch('release_packaging.create_dmg'), patch('release_packaging.run', side_effect=tool),
              patch('release_packaging.publish_cohort') as publish):
            with self.assertRaisesRegex(ValueError, 'delivery archives do not contain the exact stapled app'):
                finish(self.root, self.stage, self.inputs, self.config)
            publish.assert_not_called()

    def test_source_pair_swap_after_checkpoint_stops_before_notary(self):
        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.notarize', side_effect=ValueError('fixture stopped')) as notary,
              patch('release_packaging.verify')):
            with self.assertRaisesRegex(ValueError, 'fixture stopped'):
                finish(self.root, self.stage, self.inputs, self.config)
            self.source_archive.write_bytes(b'separate source archive')
            self.source_receipt.write_text(json.dumps({**self.verified_source, 'archive_sha256': digest(self.source_archive)}))
            with self.assertRaisesRegex(ValueError, 'changed after preparing.*Restore the original corresponding-source archive'):
                finish(self.root, self.stage, resume_inputs(self.stage, self.config), self.config, resuming=True)
            notary.assert_called_once()

    def test_complete_legacy_stage_verifies_source_and_upgrades_checkpoint(self):
        legacy = {**self.inputs, 'schema': 1, 'identity': self.config['identity'], 'team': self.config['team'],
                  'app_upload_sha256': digest(self.app_upload)}
        record = self.stage / 'resume-release.json'
        record.write_text(json.dumps(legacy))
        self.source_receipt.write_text(json.dumps({key: value for key, value in self.verified_source.items()
                                                   if key != 'app_payload_sha256'}))
        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.notarize', side_effect=ValueError('fixture stopped')), patch('release_packaging.verify')):
            with self.assertRaisesRegex(ValueError, 'fixture stopped'):
                finish(self.root, self.stage, resume_inputs(self.stage, self.config), self.config, resuming=True)
        self.assertEqual(self.source_verifications, 1)
        self.assertEqual(json.loads(self.source_receipt.read_text()), self.verified_source)
        self.assertEqual(resume_inputs(self.stage, self.config)['schema'], 2)

    def test_missing_source_receipt_stops_before_notary(self):
        self.source_receipt.unlink()
        with (patch('release_packaging.source_revision', return_value=self.source),
              patch('release_packaging.notarize') as notary):
            with self.assertRaisesRegex(ValueError, 'source archive or receipt is missing.*prepare a new candidate'):
                finish(self.root, self.stage, self.inputs, self.config)
            notary.assert_not_called()


if __name__ == '__main__':
    unittest.main()
