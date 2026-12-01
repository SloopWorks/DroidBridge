#!/usr/bin/env python3
"""Independent byte/layout audit of a companion corresponding-source candidate.

Reads archive and signed app only. Does not extract, execute packaged code,
contact a device, upload, or assert legal compliance.
"""
import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import plistlib
import shutil
import subprocess
import tarfile
import tempfile

from release_artifacts import application_payload, directory_inventory, inventory_digest
from scrcpy_fallback_provenance import (FALLBACK_ARCHIVE_DIRECTORY, FALLBACK_ARCHIVE_FILES, FALLBACK_NOTICE_DIRECTORY,
                                        FALLBACK_PATCH, SCRCPY_COMMIT, git_file_sha256, validate_signed_fallback)

parser = argparse.ArgumentParser()
parser.add_argument('--archive', type=Path, required=True)
parser.add_argument('--app', type=Path, required=True)
parser.add_argument('--expected-commit', required=True)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
prefix = 'DroidAlly-Corresponding-Source/'


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def git_archive_sha256(repository, source_prefix, revision):
    with tempfile.TemporaryFile() as stream:
        subprocess.run(['git', '-C', str(repository), 'archive', '--format=tar',
                        '--prefix=' + source_prefix, revision], check=True, stdout=stream, timeout=120)
        stream.seek(0)
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def verify_git_source(archive, bundle, name, revision, source_sha):
    with tempfile.TemporaryDirectory(prefix='droidally-source-git-') as directory:
        repository = Path(directory)
        bundle_path = repository / 'source.bundle'
        with archive.extractfile(bundle) as source, bundle_path.open('wb') as target:
            shutil.copyfileobj(source, target)
        subprocess.run(['git', 'init', '--bare', '--quiet', str(repository / 'objects.git')], check=True, timeout=30)
        git = ['git', '-C', str(repository / 'objects.git')]
        subprocess.run([*git, 'bundle', 'unbundle', str(bundle_path)], check=True, capture_output=True, timeout=120)
        actual = subprocess.check_output([*git, 'rev-parse', revision + '^{commit}'], text=True, timeout=30).strip()
        require(actual == revision, 'Bundled Git source lacks the recorded revision: ' + name)
        require(git_archive_sha256(repository / 'objects.git', name + '/', revision) == source_sha,
                'Source archive differs from the recorded Git revision: ' + name)


commit = subprocess.check_output(['git', 'rev-parse', args.expected_commit + '^{commit}'], cwd=root, text=True).strip()
subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(args.app)], check=True, capture_output=True)
app_info = plistlib.loads((args.app / 'Contents/Info.plist').read_bytes())
signature = subprocess.check_output(['/usr/bin/codesign', '-d', '--verbose=4', str(args.app)],
                                    stderr=subprocess.STDOUT, text=True)
developer_id = 'Authority=Developer ID Application:' in signature
if developer_id or app_info.get('DroidAllySourceCommit'):
    require(app_info.get('DroidAllySourceCommit') == commit, 'Signed app source identity differs from archive candidate')
resources = args.app / 'Contents/Resources'
with tarfile.open(args.archive) as archive:
    members = archive.getmembers()
    require(len(members) <= 10000 and sum(m.size for m in members) <= 1_073_741_824, 'Archive exceeds review bounds')
    files = {}
    paths = set()
    for member in members:
        parts = PurePosixPath(member.name)
        require(not parts.is_absolute() and '..' not in parts.parts and parts.as_posix() == member.name
                and (member.name == prefix.rstrip('/') or member.name.startswith(prefix)), 'Unsafe archive path')
        require(member.name not in paths, 'Duplicate archive path identity')
        paths.add(member.name)
        require(member.isdir() or member.isfile(), 'Archive contains a link or special entry')
        if member.isfile():
            require(member.name.startswith(prefix), 'Archive root must be a directory')
            require(member.size <= 536_870_912, 'Oversized archive member')
            files[member.name[len(prefix):]] = member

    def read(name, maximum=4_194_304):
        member = files[name]
        require(member.size <= maximum, 'Metadata exceeds byte bound: ' + name)
        return archive.extractfile(member).read()

    def hash_member(name, algorithm='sha256'):
        member = files[name]
        value = hashlib.new(algorithm)
        if algorithm == 'sha1':
            value.update(('blob ' + str(member.size) + '\0').encode())
        with archive.extractfile(member) as stream:
            for block in iter(lambda: stream.read(1048576), b''):
                value.update(block)
        return value.hexdigest()

    identities = json.loads(read('BUILD_IDENTITIES.json'))
    require(identities['droidally_commit'] == commit, 'Wrong committed candidate')
    sums = {}
    for line in read('SOURCE-SHA256SUMS').decode().splitlines():
        sha, name = line.split('  ', 1)
        require(name not in sums and len(sha) == 64, 'Duplicate or invalid checksum identity')
        sums[name] = sha
    require(set(sums) == set(files) - {'SOURCE-SHA256SUMS'}, 'Checksum cohort does not cover the exact archive files')
    for name, sha in sums.items():
        require(hash_member(name) == sha, 'Archive checksum mismatch: ' + name)

    tracked = subprocess.check_output(['git', 'ls-tree', '-r', '-z', commit], cwd=root).split(b'\0')
    tracked_names = set()
    archive_transforms = []
    for entry in tracked:
        if not entry:
            continue
        metadata, raw_name = entry.split(b'\t', 1)
        mode, kind, oid = metadata.decode().split(' ')
        name = raw_name.decode()
        if name.split('/')[0] in {'verification', 'dist', 'Vendor'}:
            continue
        require(kind == 'blob' and mode in ('100644', '100755'), 'Unreviewed source object: ' + name)
        require(files['DroidAlly/' + name].mode & 0o111 == int(mode, 8) & 0o111, 'Archived executable mode differs: ' + name)
        actual_oid = hash_member('DroidAlly/' + name, 'sha1')
        if name == 'AndroidCompanion/gradlew.bat':
            attributes = read('DroidAlly/.gitattributes').decode().splitlines()
            require('AndroidCompanion/gradlew.bat text eol=crlf' in attributes, 'Unapproved archive line-ending transformation')
            raw = read('DroidAlly/' + name, 65536)
            normalized = raw.replace(b'\r\n', b'\n')
            require(raw == normalized.replace(b'\n', b'\r\n'), 'Mixed Gradle Windows launcher endings')
            actual_oid = hashlib.sha1(('blob ' + str(len(normalized)) + '\0').encode() + normalized).hexdigest()
            archive_transforms.append({'path': name, 'transformation': 'Committed Git eol=crlf archive conversion; normalized Git blob verified'})
        require(actual_oid == oid, 'Archived source differs from Git candidate: ' + name)
        tracked_names.add(name)
    archived_names = {name.removeprefix('DroidAlly/') for name in files if name.startswith('DroidAlly/')}
    require(archived_names == tracked_names, 'Product source archive contains files outside the committed candidate cohort')

    manifest_bytes = read('runtime-sources/MANIFEST.json')
    require(hashlib.sha256(manifest_bytes).hexdigest() == identities['runtime_manifest_sha256'], 'Source manifest binding changed')
    manifest = json.loads(manifest_bytes)
    provided = {(item['name'], item['version']) for item in manifest}
    required = set()
    for origin in json.loads((resources / 'Runtime/dependencies.json').read_text()).values():
        parts = Path(origin).parts
        index = parts.index('Cellar')
        required.add((parts[index + 1], parts[index + 2]))
    require(provided == required and len(provided) == len(manifest), 'Runtime/source formula cohort differs')
    packaged_formulae = json.loads((resources / 'licenses/homebrew-formulae.json').read_text())['formulae']
    formulae_by_name = {item['name']: item for item in packaged_formulae}
    notices_by_name = json.loads((resources / 'licenses/runtime-notices.json').read_text())
    require(set(formulae_by_name) == set(notices_by_name) == {name for name, _ in required}
            and len(formulae_by_name) == len(packaged_formulae), 'Signed formula and notice cohorts differ from runtime')
    sealed_recipe_count = 0
    for item in manifest:
        name, version = item['name'], item['version']
        formula_root = 'runtime-sources/' + name + '-' + version + '/'
        formula = formulae_by_name[name]
        app_notice = notices_by_name[name]
        require(app_notice['version'] == version, 'Signed formula version differs from runtime: ' + name)
        require(json.loads(read(formula_root + 'formula.json')) == formula, 'Staged formula metadata differs from the signed app: ' + name)
        require(app_notice['notices'] and all((resources / 'licenses' / notice).is_file() for notice in app_notice['notices']),
                'Signed app is missing formula license notices: ' + name)
        source = 'runtime-sources/' + item['source']
        require(source.startswith(formula_root), 'Source is outside its formula directory: ' + name)
        require(hash_member(source) == item['source_sha256'], 'Dependency source hash changed: ' + name)
        stable = formula['urls']['stable']
        require(item['url'] == stable['url'] and item.get('revision') == stable.get('revision'),
                'Source origin differs from the signed app: ' + name)
        if stable.get('checksum'):
            require(item['source_sha256'] == stable['checksum'] and not item.get('git_bundle'),
                    'Source checksum differs from the installed formula: ' + name)
        else:
            revision = stable['revision']
            require(len(revision) == 40 and all(char in '0123456789abcdef' for char in revision),
                    'Installed formula lacks an exact Git revision: ' + name)
            bundle = 'runtime-sources/' + item['git_bundle']
            require(bundle.startswith(formula_root) and hash_member(bundle) == item['git_bundle_sha256'],
                    'Dependency source history changed: ' + name)
            verify_git_source(archive, files[bundle], name, revision, item['source_sha256'])
        recipe = formula_root + name + '.rb'
        require(hash_member(recipe) == item['recipe_sha256'], 'Dependency recipe changed')
        if developer_id or 'recipe_sha256' in app_notice:
            require(item['recipe_sha256'] == app_notice.get('recipe_sha256'),
                    'Source recipe lacks the matching signed installed identity: ' + name)
            sealed_recipe_count += 1

    provenance_bytes = read('adb-source-runtime/BUILD_PROVENANCE.json')
    require(hashlib.sha256(provenance_bytes).hexdigest() == identities['adb_source_provenance_sha256'], 'ADB provenance identity changed')
    notices = resources / 'licenses/adb-source-runtime'
    require((notices / 'BUILD_PROVENANCE.json').read_bytes() == provenance_bytes, 'App ADB provenance differs')
    provenance = json.loads(provenance_bytes)
    runtime_bytes = read('adb-source-runtime/adb-runtime.json')
    require((resources / 'Runtime/bin/adb-runtime.json').read_bytes() == runtime_bytes, 'App ADB inventory differs')
    require(hashlib.sha256(runtime_bytes).hexdigest() == identities['adb_runtime_manifest_sha256'] == provenance['runtime_manifest_sha256'], 'ADB runtime identity changed')
    for item in json.loads(runtime_bytes)['files']:
        require(digest(resources / 'Runtime/bin' / item['name']) == item['sha256'], 'Actual shipped ADB file differs')
    closure_path = provenance['source_closure']['path']
    require(hash_member('adb-source-runtime/' + closure_path) == provenance['source_closure']['sha256']
            and digest(notices / closure_path) == provenance['source_closure']['sha256'], 'ADB source closure changed')
    for category in ('sources', 'patches', 'recipes'):
        for item in provenance[category]:
            relative = item.get('staged_source', item.get('path'))
            require(hash_member('adb-source-runtime/' + relative) == item['sha256'], 'ADB source input changed')
            if category in {'patches', 'recipes'}:
                repository_directory = 'scripts/patches/' if category == 'patches' else 'scripts/'
                require(hash_member('DroidAlly/' + repository_directory + PurePosixPath(relative).name) == item['sha256'],
                        'ADB source input differs from the committed candidate: ' + relative)
    for item in provenance['notices']:
        require(hash_member('adb-source-runtime/' + item['path']) == item['sha256'], 'ADB notice changed')
        require(digest(notices / Path(item['path']).name) == item['sha256'], 'App ADB notice differs')
    require(identities['scrcpy_commit'] == SCRCPY_COMMIT
            and hash_member('scrcpy-5.0.1.tar') == identities['scrcpy_source_sha256']
            and git_archive_sha256(root / 'Vendor/scrcpy', 'scrcpy-5.0.1/', SCRCPY_COMMIT) == identities['scrcpy_source_sha256'],
            'Source archive differs from the pinned scrcpy commit')
    fallback_provenance = validate_signed_fallback(
        resources, required=FALLBACK_PATCH in tracked_names, source_sha256=lambda path: hash_member('DroidAlly/' + path),
        upstream_license_sha256=git_file_sha256(root / 'Vendor/scrcpy', SCRCPY_COMMIT, 'LICENSE'))
    fallback_prefix = FALLBACK_ARCHIVE_DIRECTORY + '/'
    fallback_names = {name.removeprefix(fallback_prefix) for name in files if name.startswith(fallback_prefix)}
    fallback_identity = 'scrcpy_fallback_provenance_sha256'
    if fallback_provenance is None:
        require(not fallback_names and fallback_identity not in identities, 'Source archive claims fallback provenance missing from the app')
    else:
        fallback_digest = hashlib.sha256(fallback_provenance).hexdigest()
        require(fallback_names == set(FALLBACK_ARCHIVE_FILES), 'Source archive lacks the exact fallback receipt and notices')
        require(identities.get(fallback_identity) == fallback_digest
                and read(fallback_prefix + 'build-provenance.json') == fallback_provenance,
                'Archived fallback provenance differs from the signed app')
        for notice in FALLBACK_ARCHIVE_FILES[1:]:
            require(read(fallback_prefix + notice) == (resources / FALLBACK_NOTICE_DIRECTORY / notice).read_bytes(),
                    'Archived fallback notice differs from the signed app: ' + notice)
    audio_patch = 'audio-output-ready.patch'
    require(hash_member('DroidAlly/scripts/patches/' + audio_patch)
            == digest(resources / 'licenses/droidally-audio-client' / audio_patch), 'Packaged audio client patch differs from the committed source')

result = {'status': 'passed', 'scope': 'Independent source/archive/app byte-binding review; provisional candidate, no installed interoperability or legal compliance claim',
          'archive_sha256': digest(args.archive), 'droidally_commit': commit, 'archive_members': len(members), 'hashed_files': len(sums),
          'app_payload_sha256': inventory_digest(application_payload(directory_inventory(args.app), allow_ticket=True)),
          'git_source_blobs_verified': len(tracked_names), 'committed_archive_transformations': archive_transforms, 'dependency_formula_versions': sorted('/'.join(x) for x in provided),
          'signed_formula_recipe_identities_verified': sealed_recipe_count,
          'adb_runtime_manifest_sha256': identities['adb_runtime_manifest_sha256'], 'adb_notices': len(provenance['notices']),
          'links_or_special_entries': 0, 'deep_strict_app_signature_verified': True}
if fallback_provenance is not None:
    result[fallback_identity] = fallback_digest
args.output.parent.mkdir(parents=True, exist_ok=True)
args.output.write_text(json.dumps(result, indent=2) + '\n')
print(json.dumps(result, indent=2))
