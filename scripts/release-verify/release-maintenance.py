#!/usr/bin/env python3
"""Prepare retained clients before signing. Verify signed publication before pruning releases."""
import argparse
import hashlib
import json
import os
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


def signed_assets(repo, tag):
    """Use the exact same trust anchor and manifest rules as the client updater."""
    filename = 'open-box-release-manifest.json'
    with tempfile.TemporaryDirectory(prefix='openbox-verify-signature-') as tmp:
        gh('release', 'download', tag, '--repo', repo, '--pattern', filename,
           '--pattern', filename + '.sig', '--dir', tmp)
        engine = Path(__file__).resolve().parents[2] / 'core/engine'
        manifest = json.loads(subprocess.check_output([
            'go', '-C', str(engine), 'run', '../../scripts/sign-release-manifest.go',
            '--verify', '--version', tag, '--dir', str(Path(tmp).resolve())]))
        return {record['name']: record for record in manifest['assets']}


def require_signed_pair(records, verified):
    for suffix, prefix in [('', ''), ('.sha256', 'checksum_')]:
        name = verified['name'] + suffix
        record = records.get(name)
        if not record or (record['size'], record['sha256']) != (verified[prefix+'size'], verified[prefix+'digest']):
            raise ValueError(f'Missing or mismatched signed asset: {name}; nothing deleted')


def verify_publication(repo, clients, removed, current):
    manifests = {}
    for platform, item in clients.items():
        retained = item['release']
        name = item['asset']['name']
        sources = matching_removed_sources(removed, name)
        expected = None
        for source in sources:
            expected = verify_client_asset(repo, source, name, expected=expected)
        actual = verify_client_asset(repo, retained, name, expected=expected)
        # Migrated assets must be covered by their new host. Linux uses the
        # signed record even when its existing host remains in the window.
        if sources or retained['id'] == current['id'] or platform == 'Linux amd64':
            tag = retained['tag_name']
            if tag not in manifests:
                manifests[tag] = signed_assets(repo, tag)
            require_signed_pair(manifests[tag], actual)
    tag = current['tag_name']
    notes = current.get('body') or ''
    desired = with_client_links(notes, clients)
    if desired.strip() != notes.strip():
        raise ValueError('Client links differ from signed publication; prepare them before signing')
    verified = verify_client_asset(repo, current, 'release-notes.md')
    if verified['digest'] != hashlib.sha256(desired.encode()).hexdigest():
        raise ValueError('Published release body differs from release-notes.md')
    if tag not in manifests:
        manifests[tag] = signed_assets(repo, tag)
    require_signed_pair(manifests[tag], verified)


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
    for platform in CLIENTS:
        if platform not in latest:
            continue
        item = latest[platform]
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


def prepare_release(repo, releases, directory, tag, notes_file=None):
    """Forecast the retained window with the candidate in first place. No remote writes."""
    if not re.fullmatch(r'v[0-9]+(?:[.][0-9]+){2,3}', tag):
        raise ValueError('Invalid candidate release tag')
    if any(not r.get('draft') and r['tag_name'] == tag for r in releases):
        raise ValueError('Cannot change the assets of an already published release')
    notes = directory / 'release-notes.md'
    checksum = directory / 'release-notes.md.sha256'
    if notes.is_symlink() or checksum.is_symlink():
        raise ValueError('Refusing to overwrite linked release notes')
    body = (notes_file or notes).read_text()
    target = dict(id='candidate', tag_name=tag, published_at='9999', assets=[])
    def candidate_asset(name):
        return dict(name=name, browser_download_url=f'https://github.com/{repo}/releases/download/{tag}/{name}')
    for path in sorted(directory.iterdir()):
        if any(re.fullmatch(pattern, path.name) for pattern in CLIENTS.values()):
            pair = [path, directory / (path.name + '.sha256')]
            if any(f.is_symlink() or not f.is_file() for f in pair):
                raise ValueError(f'Missing or linked candidate pair: {path.name}')
            target['assets'].extend(candidate_asset(f.name) for f in pair)
            actual = verify_client_asset(repo, target, path.name, local_dir=directory)
            for source in matching_removed_sources(releases, path.name):
                verify_client_asset(repo, source, path.name, expected=actual)
    _, _, latest, carry, _ = plan([target, *releases])
    linux = latest.get('Linux amd64')
    linux_pair = None
    if linux and linux['release'] is not target:
        # Even a retained legacy host may predate signed manifests. Copy a
        # verified pair into this candidate instead of linking to an unusable host.
        host, name = linux['release'], linux['asset']['name']
        manifest = 'open-box-release-manifest.json'
        names = {asset['name'] for asset in host['assets']}
        linux_pair = verify_client_asset(repo, host, name)
        if manifest not in names and manifest + '.sig' not in names:
            carry['Linux amd64'] = linux
        else:
            records = signed_assets(repo, host['tag_name'])
            if name not in records or name + '.sha256' not in records:
                carry['Linux amd64'] = linux
            for suffix, prefix in [('', ''), ('.sha256', 'checksum_')]:
                record = records.get(name + suffix)
                if record and (record['size'], record['sha256']) != (linux_pair[prefix+'size'], linux_pair[prefix+'digest']):
                    raise ValueError(f'Linux host signature disagrees with published pair: {name}')
    for item in carry.values():
        name = item['asset']['name']
        source = item['release']
        if any((directory / f).exists() or (directory / f).is_symlink() for f in (name, name + '.sha256')):
            raise ValueError(f'Candidate file conflict: {name}')
        with tempfile.TemporaryDirectory(dir=directory) as tmp:
            gh('release', 'download', source['tag_name'], '--repo', repo, '--pattern', name,
               '--pattern', name + '.sha256', '--dir', tmp)
            baseline = linux_pair if item is linux else None
            verified = verify_client_asset(repo, source, name, expected=baseline, local_dir=tmp)
            for f in (name, name + '.sha256'):
                os.link(Path(tmp) / f, directory / f)
                target['assets'].append(candidate_asset(f))
            verify_client_asset(repo, target, name, expected=verified, local_dir=directory)
    _, _, latest, pending, _ = plan([target, *releases])
    if pending:
        raise ValueError('Incomplete candidate client set')
    notes.write_text(with_client_links(body, latest))
    checksum.write_text(sha256_file(notes) + '  release-notes.md\n')
    print(f'Prepared {len(carry)} carried clients and release notes for {tag}. Sign the final directory now.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', default='liandu2024/Open-Box')
    parser.add_argument('--apply', action='store_true')
    parser.add_argument('--prepare-dir', type=Path, help='Prepare local candidate clients and notes before signing')
    parser.add_argument('--tag', help='Unpublished candidate release tag')
    parser.add_argument('--notes-file', type=Path, help='Source for candidate notes (only with --prepare-dir)')
    args = parser.parse_args()
    if not re.fullmatch(r'[\w.-]+/[\w.-]+', args.repo):
        parser.error('Invalid repository')
    if bool(args.prepare_dir) != bool(args.tag) or (args.prepare_dir and args.apply) or (args.notes_file and not args.prepare_dir):
        parser.error('Use --prepare-dir DIR --tag TAG [--notes-file FILE] before signing, separately from --apply')
    releases = inventory(args.repo)
    if args.prepare_dir:
        return prepare_release(args.repo, releases, args.prepare_dir, args.tag, args.notes_file)
    retained, removed, latest, carry, target = plan(releases)
    print(json.dumps({'keep': [r['tag_name'] for r in retained], 'delete': [r['tag_name'] for r in removed],
        'latestClients': {p: c['release']['tag_name'] for p, c in latest.items()},
        'carryBeforeDelete': {p: c['asset']['name'] for p, c in carry.items()}}, ensure_ascii=False, indent=2))
    if not args.apply:
        return
    if not target:
        raise ValueError('No stable release to maintain')
    if carry:
        raise ValueError('Unpublished client assets remain; run --prepare-dir before signing a new release; nothing deleted')
    refreshed = inventory(args.repo)
    kept_now, removed_now, clients_now, pending, current = plan(refreshed)
    # Concurrent publishing must be reviewed in another run, not silently delete a changed set.
    if [r['id'] for r in kept_now] != [r['id'] for r in retained]:
        raise ValueError('Releases changed during maintenance; nothing deleted')
    if [r['id'] for r in removed_now] != [r['id'] for r in removed]:
        raise ValueError('Release deletion set changed; nothing deleted')
    if pending:
        raise ValueError('Latest clients remain outside retained window; nothing deleted')
    verify_publication(args.repo, clients_now, removed_now, current)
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
