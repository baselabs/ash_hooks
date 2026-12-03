#!/usr/bin/env bash
# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

# Build and inspect the exact candidate archive in this checkout.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
mkdir -p _build/release
version="$(elixir scripts/read-mix-version.exs mix.exs)"
archive="$root/_build/release/ash_hooks-$version.tar"
if [ "$#" -gt 0 ]; then
  [ "$#" -eq 2 ] && [ "$1" = "--inspect" ] || { echo "usage: check-package.sh [--inspect <archive>]" >&2; exit 1; }
  archive="$2"
else
  env -u ASH_HOOKS_NO_OPTIONAL mix hex.build --output "$archive"
fi
python3 - "$archive" "$version" <<'PY'
import hashlib, io, pathlib, posixpath, re, sys, tarfile
from urllib.parse import unquote, urlsplit
archive = pathlib.Path(sys.argv[1])
with tarfile.open(archive) as outer:
    content = outer.extractfile('contents.tar.gz').read()
    metadata = outer.extractfile('metadata.config').read().decode()
assert '{<<"version">>,<<"' + sys.argv[2] + '">>}' in metadata, 'package version mismatch'
# hex 2.5 emits each requirement entry with `name` first; hex 2.6
# alphabetizes (`app` first) — parse field-order agnostic: take every
# bracketed entry, keep those carrying a name field
requirements = {}
for entry in re.findall(r'\[\s*\{[^[\]]*?\}\s*\]', metadata, re.S):
    matched = re.search(r'\{<<"name">>,<<"([^"]+)">>\}', entry)
    if matched:
        requirements[matched.group(1)] = entry
for name in ['oban', 'plug']:
    assert name in requirements, f'optional requirement missing: {name}'
    assert '{<<"optional">>,true}' in requirements[name], f'requirement not optional: {name}'
with tarfile.open(fileobj=io.BytesIO(content), mode='r:gz') as inner:
    names = set(inner.getnames())
    required = {
        'README.md', 'CHANGELOG.md', 'usage-rules.md',
        'SECURITY.md', 'CONTRIBUTING.md', 'LICENSE', 'LICENSES/MIT.txt',
        'documentation/tutorials/get-started.md',
        'documentation/tutorials/row-security.md',
        'documentation/how-to/key-custody.md',
        'documentation/how-to/tenancy-adoption-checklist.md',
        'documentation/reference/reference.md',
        'documentation/topics/support/security-guarantees.md',
        'documentation/topics/support/upgrading.md',
        'documentation/livebooks/get-started.livemd',
        'documentation/dsls/DSL-AshHooks.md',
        'documentation/dsls/DSL-AshHooks.Endpoint.md',
        'documentation/dsls/DSL-AshHooks.Subscription.md',
        'documentation/dsls/DSL-AshHooks.InboundDelivery.md',
        'documentation/dsls/DSL-AshHooks.OutboundDelivery.md',
        'documentation/dsls/DSL-AshHooks.OutboundEvent.md',
    }
    assert required <= names, f'missing package surfaces: {sorted(required - names)}'
    assert not any(name == 'test' or name.startswith('test/') for name in names), 'test files in archive'
    assert not any('.DS_Store' in name for name in names), 'OS metadata in archive'
    checked_links = 0
    for member in inner.getmembers():
        if member.isfile() and member.name.endswith(('.md', '.livemd')):
            document = inner.extractfile(member).read().decode()
            for target in re.findall(r'!?\[[^\]]*\]\(([^\s)]+)(?:\s+"[^"]*")?\)', document):
                parsed = urlsplit(target.strip('<>'))
                if parsed.scheme or parsed.netloc or not parsed.path:
                    continue
                linked = posixpath.normpath(posixpath.join(posixpath.dirname(member.name), unquote(parsed.path)))
                assert linked in names, f'package documentation link missing: {member.name} -> {target}'
                checked_links += 1
    assert checked_links > 0, 'relative documentation link instrument saw no known links'
    # Links to shipped source name this release, matching the installed text.
    # Unshipped maintainer runbooks can follow main so publishing and local
    # operations instructions remain current. Other refs must be release tags.
    # Compare paths after dropping queries/fragments and decoding them.
    repository = re.compile(r'https://github\.com/baselabs/ash_hooks/(?:blob|tree)/([^\s)<>"]+)')
    release_tag = re.compile(r'(?:baselabs_ash_hooks-)?v\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?')
    version = sys.argv[2]
    source_ref = 'v3.7.0' if version == '3.7.0' else f'baselabs_ash_hooks-v{version}'
    for member in inner.getmembers():
        if member.isfile() and member.name.endswith(('.md', '.livemd', '.ex', '.exs')):
            document = inner.extractfile(member).read().decode()
            for link in repository.findall(document):
                ref, _, path = unquote(urlsplit(link).path).partition('/')
                path = posixpath.normpath(path) if path else ''
                shipped = bool(path) and (path in names or any(n.startswith(path + '/') for n in names))
                assert release_tag.fullmatch(ref) or (ref == 'main' and not shipped), f'repository link names unsupported ref {ref}: {member.name} -> {link}'
                assert not shipped or ref == source_ref, f'repository link to a shipped file names {ref}, not {source_ref}: {member.name} -> {path}'
    for member in inner.getmembers():
        path = pathlib.PurePosixPath(member.name)
        assert not path.is_absolute() and '..' not in path.parts, 'unsafe archive path'
        assert member.isfile() or member.isdir(), 'unsupported archive member'
        if member.isfile():
            source = pathlib.Path(member.name)
            assert source.is_file(), f'archive source not in checkout: {source}'
            assert inner.extractfile(member).read() == source.read_bytes(), f'archive source mismatch: {source}'
print(f'PACKAGE OK: {len(names)} archive entries; {checked_links} relative documentation links; all bytes match checkout')
print(f'ARCHIVE: {archive}')
print(f'SHA256: {hashlib.sha256(archive.read_bytes()).hexdigest()}')
PY

python3 scripts/check-document-dashes.py --package "$archive"
