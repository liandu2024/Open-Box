#!/usr/bin/env python3
"""Plan release retention; --apply preserves client downloads before deleting old Releases."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

CLIENTS = {
    'Android': r'open-box-android-(\d+(?:\.\d+)*)\.apk',
    'macOS arm64': r'open-box-macos-(\d+(?:\.\d+)*)-arm64\.dmg',
    'Windows x64': r'open-box-windows-(\d+(?:\.\d+)*)-x64-setup\.exe',
    'Linux amd64': r'open-box-desktop-linux-(\d+(?:\.\d+)*)-amd64\.deb',
    'iOS': r'open-box-ios-(\d+(?:\.\d+)*)\.ipa',
}
START, END = '<!-- openbox-client-downloads:start -->', '<!-- openbox-client-downloads:end -->'
DIGEST_RE = re.compile(r'^sha256:([0-9a-f]{64})$')
HEX64_RE = re.compile(r'^[0-9a-f]{64}$')


def gh(*args):
    return subprocess.check_output(['gh', *args], text=True)


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def parse_asset_digest(asset):
    raw = asset.get('digest')
    if raw is None:
        return None
    match = DIGEST_RE.fullmatch(raw) if isinstance(raw, str) else None
    if not match:
        raise ValueError(f"Invalid asset digest for {asset.get('name')}: {raw!r}")
    return match[1]


def parse_asset_size(asset):
    if 'size' not in asset or asset['size'] is None:
        return None
    size = asset['size']
    if isinstance(size, bool) or not isinstance(size, int) or size <= 0:
        raise ValueError(f"Invalid asset size for {asset.get('name')}: {size!r}")
    return size


def require_uploaded_pair(release, name):
    assets = release.get('assets', [])
    binaries = [a for a in assets if a['name'] == name]
    if len(binaries) != 1 or binaries[0].get('state', 'uploaded') != 'uploaded':
        raise ValueError(f"Incomplete or missing client asset: {name} in {release['tag_name']}")
    checksums = [a for a in assets if a['name'] == name + '.sha256']
    if len(checksums) != 1 or checksums[0].get('state', 'uploaded') != 'uploaded':
        raise ValueError(f'Missing client checksum: {name}; no releases will be deleted')
    parse_asset_size(binaries[0])
    parse_asset_digest(binaries[0])
    parse_asset_size(checksums[0])
    parse_asset_digest(checksums[0])
    return binaries[0], checksums[0]


def parse_checksum_file(checksum_bytes, name):
    try:
        text = checksum_bytes.decode('utf-8')
    except UnicodeDecodeError as exc:
        raise ValueError(f'Invalid client checksum encoding for {name}') from exc
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    if len(lines) != 1:
        raise ValueError(f'Invalid client checksum format for {name}')
    cells = lines[0].split()
    if len(cells) != 2 or not HEX64_RE.fullmatch(cells[0]) or cells[1].lstrip('*') != name:
        raise ValueError(f'Client checksum mismatch for {name}')
    return cells[0]


def matching_removed_sources(removed, name):
    return [
        rel for rel in removed
        if not rel.get('draft') and not rel.get('prerelease')
        and any(a['name'] == name for a in rel.get('assets', []))
    ]


def assert_metadata_compatible(retained_rel, source_rel, name):
    r_bin, r_chk = require_uploaded_pair(retained_rel, name)
    s_bin, s_chk = require_uploaded_pair(source_rel, name)
    for label, r_asset, s_asset in (('binary', r_bin, s_bin), ('checksum', r_chk, s_chk)):
        r_size, s_size = parse_asset_size(r_asset), parse_asset_size(s_asset)
        if r_size is not None and s_size is not None and r_size != s_size:
            raise ValueError(f"Client {label} size mismatch between {retained_rel['tag_name']} and {source_rel['tag_name']}: {name}")
        r_digest, s_digest = parse_asset_digest(r_asset), parse_asset_digest(s_asset)
        if r_digest is not None and s_digest is not None and r_digest != s_digest:
            raise ValueError(f"Client {label} digest mismatch between {retained_rel['tag_name']} and {source_rel['tag_name']}: {name}")


def assert_verified_matches(actual, expected, tag):
    name = expected['name']
    if actual['size'] != expected['size']:
        raise ValueError(f"Client size mismatch in {tag}: {name} ({actual['size']} != {expected['size']})")
    if actual['digest'] != expected['digest']:
        raise ValueError(f"Client digest mismatch in {tag}: {name} ({actual['digest']} != {expected['digest']})")
    if actual['checksum_size'] != expected['checksum_size']:
        raise ValueError(f"Client checksum size mismatch in {tag}: {name}")
    if actual['checksum_digest'] != expected['checksum_digest'] or actual['checksum_bytes'] != expected['checksum_bytes']:
        raise ValueError(f"Client checksum content mismatch in {tag}: {name}")


def _verify_binary_file(path, bin_asset, tag):
    if not path.is_file():
        raise ValueError(f'Downloaded client asset missing in {tag}: {path.name}')
    size = path.stat().st_size
    if size <= 0:
        raise ValueError(f'Empty client asset in {tag}: {path.name}')
    meta_size = parse_asset_size(bin_asset)
    if meta_size is not None and size != meta_size:
        raise ValueError(f'Client size mismatch in {tag}: {path.name}')
    digest = sha256_file(path)
    meta_digest = parse_asset_digest(bin_asset)
    if meta_digest is not None and digest != meta_digest:
        raise ValueError(f'GitHub client digest mismatch in {tag}: {path.name}')
    return size, digest


def _verify_checksum_file(path, chk_asset, name, expected_binary_digest, tag):
    if not path.is_file():
        raise ValueError(f'Downloaded client checksum missing in {tag}: {path.name}')
    chk_bytes = path.read_bytes()
    chk_size = len(chk_bytes)
    if chk_size <= 0:
        raise ValueError(f'Empty client checksum in {tag}: {path.name}')
    meta_chk_size = parse_asset_size(chk_asset)
    if meta_chk_size is not None and chk_size != meta_chk_size:
        raise ValueError(f'Client checksum size mismatch in {tag}: {path.name}')
    chk_digest = hashlib.sha256(chk_bytes).hexdigest()
    meta_chk_digest = parse_asset_digest(chk_asset)
    if meta_chk_digest is not None and chk_digest != meta_chk_digest:
        raise ValueError(f'GitHub client checksum digest mismatch in {tag}: {path.name}')
    declared_digest = parse_checksum_file(chk_bytes, name)
    if declared_digest != expected_binary_digest:
        raise ValueError(f'Client checksum mismatch in {tag}: {name}')
    return chk_size, chk_digest, chk_bytes


def verify_client_asset(repo, release, name, expected=None, local_dir=None):
    """Verify a release's client installer and .sha256 pair (and match against expected if given)."""
    tag = release['tag_name']
    bin_asset, chk_asset = require_uploaded_pair(release, name)
    meta_size = parse_asset_size(bin_asset)
    meta_digest = parse_asset_digest(bin_asset)
    meta_chk_size = parse_asset_size(chk_asset)
    meta_chk_digest = parse_asset_digest(chk_asset)

    if expected is not None:
        if meta_size is not None and meta_size != expected['size']:
            raise ValueError(f'Client size mismatch in {tag}: {name}')
        if meta_digest is not None and meta_digest != expected['digest']:
            raise ValueError(f'Client digest mismatch in {tag}: {name}')
        if meta_chk_size is not None and meta_chk_size != expected['checksum_size']:
            raise ValueError(f'Client checksum size mismatch in {tag}: {name}')
        if meta_chk_digest is not None and meta_chk_digest != expected['checksum_digest']:
            raise ValueError(f'Client checksum digest mismatch in {tag}: {name}')

    if local_dir is not None:
        root = Path(local_dir)
        size, digest = _verify_binary_file(root / name, bin_asset, tag)
        chk_size, chk_digest, chk_bytes = _verify_checksum_file(root / (name + '.sha256'), chk_asset, name, digest, tag)
    else:
        need_binary = meta_size is None or meta_digest is None
        need_checksum = expected is None or meta_chk_size is None or meta_chk_digest is None
        if need_binary or need_checksum:
            patterns = []
            if need_binary:
                patterns.extend(['--pattern', name])
            if need_checksum:
                patterns.extend(['--pattern', name + '.sha256'])
            with tempfile.TemporaryDirectory(prefix='openbox-verify-client-') as tmp:
                gh('release', 'download', tag, '--repo', repo, *patterns, '--dir', tmp)
                root = Path(tmp)
                if need_binary:
                    size, digest = _verify_binary_file(root / name, bin_asset, tag)
                    if expected is not None:
                        if size != expected['size']:
                            raise ValueError(f"Client size mismatch in {tag}: {name} ({size} != {expected['size']})")
                        if digest != expected['digest']:
                            raise ValueError(f"Client digest mismatch in {tag}: {name} ({digest} != {expected['digest']})")
                else:
                    size, digest = meta_size, meta_digest
                if need_checksum:
                    chk_size, chk_digest, chk_bytes = _verify_checksum_file(root / (name + '.sha256'), chk_asset, name, digest, tag)
                else:
                    chk_size = expected['checksum_size']
                    chk_digest = expected['checksum_digest']
                    chk_bytes = expected['checksum_bytes']
        else:
            size, digest = meta_size, meta_digest
            chk_size = expected['checksum_size']
            chk_digest = expected['checksum_digest']
            chk_bytes = expected['checksum_bytes']

    verified = {
        'name': name,
        'size': size,
        'digest': digest,
        'checksum_size': chk_size,
        'checksum_digest': chk_digest,
        'checksum_bytes': chk_bytes,
    }
    if expected is not None:
        assert_verified_matches(verified, expected, tag)
    return verified


def verify_retained_clients(repo, clients_now, removed_now, verified_sources=None):
    """Before deleting any old Release, verify every retained-window client asset is consistent and matches its source."""
    verified_sources = verified_sources or {}
    for platform, item in clients_now.items():
        retained_rel = item['release']
        name = item['asset']['name']
        sources = matching_removed_sources(removed_now, name)
        key = (platform, name)
        if key in verified_sources:
            verified_source_id, expected = verified_sources[key]
            for source_rel in sources:
                if source_rel['id'] != verified_source_id:
                    verify_client_asset(repo, source_rel, name, expected=expected)
            verify_client_asset(repo, retained_rel, name, expected=expected)
        elif sources:
            expected = None
            for source_rel in sources:
                expected = verify_client_asset(repo, source_rel, name, expected=expected)
            verify_client_asset(repo, retained_rel, name, expected=expected)
        else:
            verify_client_asset(repo, retained_rel, name)


def inventory(repo):
    pages = json.loads(gh('api', f'repos/{repo}/releases?per_page=100', '--paginate', '--slurp'))
    return [release for page in pages for release in page]


def client_assets(releases):
    latest = {}
    for release in sorted(releases, key=lambda r: r.get('published_at') or '', reverse=True):
        if release.get('draft') or release.get('prerelease'):
            continue
        for asset in release['assets']:
            for platform, pattern in CLIENTS.items():
                match = re.fullmatch(pattern, asset['name'])
                if not match or asset.get('state', 'uploaded') != 'uploaded':
                    continue
                version = tuple(map(int, match[1].split('.')))
                version += (0,) * (8 - len(version))
                if platform not in latest or version > latest[platform]['version']:
                    latest[platform] = {'version': version, 'release': release, 'asset': asset}
    return latest


def plan(releases, keep=10):
    published = sorted((r for r in releases if not r.get('draft')), key=lambda r: r['published_at'], reverse=True)
    retained, removed = published[:keep], published[keep:]
    latest = client_assets(published)
    retained_ids = {r['id'] for r in retained}
    carry = {p: c for p, c in latest.items() if c['release']['id'] not in retained_ids}
    target = next((r for r in retained if not r.get('prerelease')), None)
    if carry and target is None:
        raise ValueError('No stable release in retained window; cannot safely preserve stable clients')
    # Reject incomplete copies, target conflicts, and known metadata mismatches before planning any deletion.
    for item in latest.values():
        rel = item['release']
        name = item['asset']['name']
        require_uploaded_pair(rel, name)
        if rel['id'] in retained_ids:
            for source_rel in matching_removed_sources(removed, name):
                assert_metadata_compatible(rel, source_rel, name)
    for item in carry.values():
        name = item['asset']['name']
        if any(a['name'] in (name, name + '.sha256') for a in target.get('assets', [])):
            raise ValueError(f'Conflicting client asset in target release: {name}')
    return retained, removed, latest, carry, target


def with_client_links(body, latest):
    # Older panels render HTML comments literally. Keep public notes marker-free,
    # and use the visible heading to replace this section on subsequent runs.
    lines = ['### 客户端下载', '']
    for platform, item in latest.items():
        asset = item['asset']
        version = re.fullmatch(CLIENTS[platform], asset['name'])[1]
        lines.append(f"- [{platform} · {version}]({asset['browser_download_url']})")
    section = '\n'.join(lines)
    if START in body:
        if END not in body:
            raise ValueError('Unclosed client download section')
        return re.sub(re.escape(START) + r'.*?' + re.escape(END), lambda _: section, body, flags=re.S).strip() + '\n'
    heading = r'^### 客户端下载[ \t]*(?:\r?\n|$)[\s\S]*?(?=^#{1,3}[ \t]+|\Z)'
    if re.search(heading, body, flags=re.M):
        return re.sub(heading, lambda _: section + '\n\n', body, count=1, flags=re.M).strip() + '\n'
    return body.rstrip() + '\n\n' + section + '\n'


def publish_notes(repo, tag, body):
    # The updater also downloads this asset when the GitHub API is unavailable.
    with tempfile.TemporaryDirectory(prefix='openbox-release-notes-') as tmp:
        note = Path(tmp) / 'release-notes.md'
        note.write_text(body)
        checksum = Path(tmp) / 'release-notes.md.sha256'
        checksum.write_text(hashlib.sha256(note.read_bytes()).hexdigest() + '  release-notes.md\n')
        gh('release', 'upload', tag, str(note), str(checksum), '--repo', repo, '--clobber')
        gh('release', 'edit', tag, '--repo', repo, '--notes-file', str(note))
    remote = json.loads(gh('api', f'repos/{repo}/releases/tags/{tag}'))
    assert remote['body'].strip() == body.strip(), 'Published release body mismatch'
    asset = next(a for a in remote['assets'] if a['name'] == 'release-notes.md')
    assert asset.get('digest') == 'sha256:' + hashlib.sha256(body.encode()).hexdigest(), 'Published notes digest mismatch'


def preserve_client(repo, item, target):
    source, asset = item['release'], item['asset']
    name = asset['name']
    if any(a['name'] in (name, name + '.sha256') for a in target.get('assets', [])):
        raise ValueError(f'Conflicting client asset in target release: {name}')
    with tempfile.TemporaryDirectory(prefix='openbox-preserve-client-') as tmp:
        gh('release', 'download', source['tag_name'], '--repo', repo, '--pattern', name, '--pattern', name + '.sha256', '--dir', tmp)
        verified = verify_client_asset(repo, source, name, local_dir=tmp)
        binary = Path(tmp) / name
        checksum = Path(tmp) / (name + '.sha256')
        gh('release', 'upload', target['tag_name'], str(binary), str(checksum), '--repo', repo)
    current = json.loads(gh('api', f"repos/{repo}/releases/{target['id']}"))
    verify_client_asset(repo, current, name, expected=verified)
    return verified


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', default='liandu2024/Open-Box')
    parser.add_argument('--apply', action='store_true')
    parser.add_argument('--notes-file', type=Path, help='Replace latest stable notes, retaining latest client links')
    args = parser.parse_args()
    if not re.fullmatch(r'[\w.-]+/[\w.-]+', args.repo):
        parser.error('Invalid repository')
    releases = inventory(args.repo)
    retained, removed, latest, carry, target = plan(releases)
    print(json.dumps({'keep': [r['tag_name'] for r in retained], 'delete': [r['tag_name'] for r in removed],
        'latestClients': {p: c['release']['tag_name'] for p, c in latest.items()},
        'carryBeforeDelete': {p: c['asset']['name'] for p, c in carry.items()}}, ensure_ascii=False, indent=2))
    if not args.apply:
        return
    if not target:
        raise ValueError('No stable release to maintain')
    verified_sources = {}
    for platform, item in carry.items():
        verified = preserve_client(args.repo, item, target)
        verified_sources[(platform, item['asset']['name'])] = (item['release']['id'], verified)
    refreshed = inventory(args.repo)
    kept_now, removed_now, clients_now, pending, current = plan(refreshed)
    # Concurrent publishing must be reviewed in another run, not silently delete a changed set.
    if [r['id'] for r in kept_now] != [r['id'] for r in retained]:
        raise ValueError('Releases changed during maintenance; nothing deleted')
    if [r['id'] for r in removed_now] != [r['id'] for r in removed]:
        raise ValueError('Release deletion set changed; nothing deleted')
    if pending:
        raise ValueError('Latest clients remain outside retained window; nothing deleted')
    if removed_now:
        verify_retained_clients(args.repo, clients_now, removed_now, verified_sources)
    body = args.notes_file.read_text() if args.notes_file else current.get('body', '')
    body = with_client_links(body, clients_now)
    if body != current.get('body', ''):
        publish_notes(args.repo, current['tag_name'], body)
    for release in removed:
        gh('release', 'delete', release['tag_name'], '--repo', args.repo, '--yes')
    final = inventory(args.repo)
    kept_final, extra, _, outstanding, _ = plan(final)
    if extra or outstanding:
        raise ValueError('Retention verification failed')
    if len(kept_final) != min(10, len(retained)):
        raise ValueError('Unexpected remaining release count')
    print('Verified: at most 10 published releases; latest client installers and links retained. Drafts and Git tags unchanged.')


if __name__ == '__main__':
    main()
