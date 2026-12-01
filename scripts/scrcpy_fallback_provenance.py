"""Verify the signed build receipt for the source-built fallback client."""
import hashlib
import json
from pathlib import Path
import re
import subprocess


SCRCPY_COMMIT = 'a60891aea193d92e7e5c3942700eca63f9d19a5f'
FALLBACK_RECIPE = 'scripts/build-scrcpy-client.sh'
FALLBACK_PATCH = 'scripts/patches/fallback-wheel-position.patch'
FALLBACK_NOTICE_DIRECTORY = 'licenses/scrcpy-host-build'
FALLBACK_ARCHIVE_DIRECTORY = 'scrcpy-fallback'
FALLBACK_ARCHIVE_FILES = ('build-provenance.json', 'LICENSE', 'NOTICE.txt')
FALLBACK_BINARIES = ('Runtime/bin/scrcpy', 'Runtime/Player.app/Contents/MacOS/scrcpy')


def git_file_sha256(repository, commit, path):
    contents = subprocess.check_output(['git', '-C', str(repository), 'show', f'{commit}:{path}'], timeout=30)
    return hashlib.sha256(contents).hexdigest()


def file_sha256(path):
    if not path.is_file() or path.is_symlink():
        raise ValueError(f'Expected a regular fallback input: {path}')
    value = hashlib.sha256()
    with path.open('rb') as stream:
        while block := stream.read(1048576):
            value.update(block)
    return value.hexdigest()


def _unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError('Duplicate field in fallback build provenance')
    return result


def validate_signed_fallback(resources, *, required, source_sha256, upstream_license_sha256):
    directory = resources / FALLBACK_NOTICE_DIRECTORY
    provenance = directory / 'build-provenance.json'
    if not provenance.exists() and not provenance.is_symlink() and not required:
        return None
    if provenance.is_symlink() or not provenance.is_file() or not 0 < provenance.stat().st_size <= 16_384:
        raise ValueError('Missing or invalid signed fallback build provenance')
    data = provenance.read_bytes()
    record = json.loads(data, object_pairs_hook=_unique_object)
    if (not isinstance(record, dict) or type(record.get('schema')) is not int or record['schema'] != 1
            or record.get('variant') != 'fallback' or record.get('scrcpy_commit') != SCRCPY_COMMIT
            or not isinstance(record.get('built_binary_sha256'), str)
            or not re.fullmatch(r'[0-9a-f]{64}', record['built_binary_sha256'])):
        raise ValueError('Fallback provenance does not identify the pinned scrcpy build')
    for field, source in (('recipe', FALLBACK_RECIPE), ('patch', FALLBACK_PATCH)):
        sha256 = source_sha256(source)
        if record.get(field) != {'path': source, 'sha256': sha256} or file_sha256(directory / Path(source).name) != sha256:
            raise ValueError(f'Fallback {field} differs from the committed source: {source}')
    license_digest = file_sha256(directory / 'LICENSE')
    notice = directory / 'NOTICE.txt'
    if (license_digest != upstream_license_sha256 or notice.is_symlink() or not notice.is_file()
            or not 0 < notice.stat().st_size <= 16_384):
        raise ValueError('Fallback license or modification notice is missing or changed')
    packaged = {name: file_sha256(resources / name) for name in FALLBACK_BINARIES}
    if record.get('bundled_binaries') != packaged:
        raise ValueError('Fallback provenance differs from the bundled standalone client or nested Player')
    return data
