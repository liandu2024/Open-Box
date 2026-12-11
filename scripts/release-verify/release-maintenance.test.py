import hashlib
import importlib.util
import io
import json
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('maintenance', Path(__file__).with_name('release-maintenance.py'))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


def release(n, client=None, draft=False, prerelease=False):
    names = [f'open-box-android-{client}.apk'] if client else []
    return {'id': n, 'tag_name': f'v0.1.{n}', 'published_at': f'2026-10-{n:02}T00:00:00Z', 'draft': draft, 'prerelease': prerelease, 'body': 'Changes',
            'assets': [{'name': name, 'state': 'uploaded', 'browser_download_url': f'https://example.test/{n}/{name}'} for name in names + [name + '.sha256' for name in names]]}


def make_client_files(name, payload, checksum_text=None):
    digest = hashlib.sha256(payload).hexdigest()
    chk_bytes = (f'{digest}  {name}\n' if checksum_text is None else checksum_text).encode('utf-8')
    return payload, chk_bytes


def attach_client(rel, name, payload, checksum_bytes, *, include_digest=True, include_size=True, include_checksum_digest=None, binary_state='uploaded', checksum_state='uploaded', include_binary=True, include_checksum=True, blobs=None):
    if include_checksum_digest is None:
        include_checksum_digest = include_digest
    tag = rel['tag_name']
    n = rel['id']
    if include_binary:
        asset = {'name': name, 'state': binary_state, 'browser_download_url': f'https://example.test/{n}/{name}'}
        if include_size:
            asset['size'] = len(payload)
        if include_digest:
            asset['digest'] = 'sha256:' + hashlib.sha256(payload).hexdigest()
        rel['assets'].append(asset)
        if blobs is not None:
            blobs[(tag, name)] = payload
    if include_checksum:
        chk_name = name + '.sha256'
        chk_asset = {'name': chk_name, 'state': checksum_state, 'browser_download_url': f'https://example.test/{n}/{chk_name}'}
        if include_size:
            chk_asset['size'] = len(checksum_bytes)
        if include_checksum_digest:
            chk_asset['digest'] = 'sha256:' + hashlib.sha256(checksum_bytes).hexdigest()
        rel['assets'].append(chk_asset)
        if blobs is not None:
            blobs[(tag, chk_name)] = checksum_bytes


class FakeGitHub:
    def __init__(self, releases, blobs, *, upload_include_digest=True, upload_corrupt_name=None):
        self.releases = releases
        self.blobs = dict(blobs)
        self.upload_include_digest = upload_include_digest
        self.upload_corrupt_name = upload_corrupt_name
        self.calls = []
        self.deleted_tags = []
        self.downloads = []

    def _by_tag(self, tag):
        return next(r for r in self.releases if r['tag_name'] == tag)

    def _by_id(self, rel_id):
        return next(r for r in self.releases if r['id'] == rel_id)

    def __call__(self, *args):
        self.calls.append(args)
        if args[:1] == ('api',):
            endpoint = args[1]
            if endpoint.endswith('/releases?per_page=100'):
                return json.dumps([self.releases])
            if '/releases/tags/' in endpoint:
                tag = endpoint.rsplit('/releases/tags/', 1)[1]
                return json.dumps(self._by_tag(tag))
            if '/releases/' in endpoint:
                rel_id = int(endpoint.rsplit('/releases/', 1)[1])
                return json.dumps(self._by_id(rel_id))
            raise AssertionError(f'Unexpected api call: {args}')
        if args[:2] == ('release', 'download'):
            tag = args[2]
            rel = self._by_tag(tag)
            patterns = []
            dest = None
            i = 3
            while i < len(args):
                if args[i] == '--pattern':
                    patterns.append(args[i + 1])
                    i += 2
                elif args[i] == '--dir':
                    dest = Path(args[i + 1])
                    i += 2
                elif args[i] == '--repo':
                    i += 2
                else:
                    raise AssertionError(f'Unexpected download arg: {args[i]}')
            self.downloads.append((tag, tuple(patterns)))
            asset_names = {a['name'] for a in rel['assets']}
            for pat in patterns:
                if pat not in asset_names or (tag, pat) not in self.blobs:
                    raise RuntimeError(f'Asset not found: {tag}/{pat}')
                (dest / pat).write_bytes(self.blobs[(tag, pat)])
            return ''
        if args[:2] == ('release', 'upload'):
            tag = args[2]
            rel = self._by_tag(tag)
            files = []
            i = 3
            while i < len(args):
                if args[i] == '--repo':
                    i += 2
                elif args[i] == '--clobber':
                    i += 1
                else:
                    files.append(Path(args[i]))
                    i += 1
            for fp in files:
                data = fp.read_bytes()
                if self.upload_corrupt_name and fp.name == self.upload_corrupt_name:
                    data = b'CORRUPTED' + data[len(b'CORRUPTED'):] if len(data) >= len(b'CORRUPTED') else b'X' * len(data)
                self.blobs[(tag, fp.name)] = data
                rel['assets'] = [a for a in rel['assets'] if a['name'] != fp.name]
                asset = {
                    'name': fp.name,
                    'state': 'uploaded',
                    'size': len(data),
                    'browser_download_url': f"https://example.test/{rel['id']}/{fp.name}",
                }
                if self.upload_include_digest or fp.name.startswith('release-notes.md'):
                    asset['digest'] = 'sha256:' + hashlib.sha256(data).hexdigest()
                rel['assets'].append(asset)
            return ''
        if args[:2] == ('release', 'edit'):
            tag = args[2]
            rel = self._by_tag(tag)
            notes_path = Path(args[args.index('--notes-file') + 1])
            rel['body'] = notes_path.read_text()
            return ''
        if args[:2] == ('release', 'delete'):
            tag = args[2]
            self.deleted_tags.append(tag)
            self.releases = [r for r in self.releases if r['tag_name'] != tag]
            return ''
        raise AssertionError(f'Unexpected gh call: {args}')


class RetentionTests(unittest.TestCase):
    def test_latest_clients_outside_ten_are_carried_before_deletion(self):
        retained, removed, latest, carry, target = m.plan([release(i, '0.1.99' if i == 1 else None) for i in range(1, 12)])
        self.assertEqual([r['id'] for r in retained], list(range(11, 1, -1)))
        self.assertEqual([r['id'] for r in removed], [1])
        self.assertEqual(carry['Android']['release']['id'], 1)
        self.assertEqual(target['id'], 11)

    def test_client_version_beats_release_date_and_drafts_are_untouched(self):
        rs = [release(1, '0.1.10'), release(2, '0.1.9'), release(3, '0.1.11', prerelease=True), release(4, '0.1.12', draft=True)]
        kept, deleted, latest, carry, _ = m.plan(rs)
        self.assertEqual(latest['Android']['release']['id'], 1)
        self.assertEqual(len(kept), 3)
        self.assertFalse(deleted or carry)

    def test_copy_into_window_removes_protection_block(self):
        rs = [release(i, '0.1.10' if i in (1, 11) else None) for i in range(1, 12)]
        _, removed, latest, carry, _ = m.plan(rs)
        self.assertEqual(latest['Android']['release']['id'], 11)
        self.assertFalse(carry)
        self.assertEqual(removed[0]['id'], 1)

    def test_missing_checksum_blocks_plan(self):
        rs = [release(i, '0.1.10' if i == 1 else None) for i in range(1, 12)]
        rs[0]['assets'].pop()
        with self.assertRaisesRegex(ValueError, 'checksum'):
            m.plan(rs)

    def test_links_keep_actual_installer_version_and_are_idempotent(self):
        latest = m.client_assets([release(2, '0.1.10')])
        body = m.with_client_links('Fix #577\n', latest)
        self.assertEqual(m.with_client_links(body, latest), body)
        self.assertIn('open-box-android-0.1.10.apk', body)
        self.assertIn('Fix #577', body)
        self.assertNotIn('<!--', body)

    def test_legacy_markers_are_removed_and_following_sections_preserved(self):
        latest = m.client_assets([release(2, '0.1.10')])
        body = 'Fix #577\n\n' + m.START + '\n### 客户端下载\n\n- old link\n' + m.END + '\n\n## 安装说明\nKeep this.\n'
        updated = m.with_client_links(body, latest)
        self.assertNotIn('openbox-client-downloads', updated)
        self.assertNotIn('old link', updated)
        self.assertIn('## 安装说明\nKeep this.', updated)
        self.assertEqual(updated.count('### 客户端下载'), 1)
        self.assertEqual(m.with_client_links(updated, latest), updated)

    def test_marker_free_links_are_updated_without_duplicate_sections(self):
        old = m.with_client_links('Fix\n', m.client_assets([release(1, '0.1.9')]))
        updated = m.with_client_links(old, m.client_assets([release(2, '0.1.10')]))
        self.assertNotIn('0.1.9', updated)
        self.assertIn('0.1.10', updated)
        self.assertEqual(updated.count('### 客户端下载'), 1)

    def test_legacy_migration_preserves_text_outside_the_marked_section(self):
        body = 'Changes\n' + m.START + '\n### 客户端下载\n- old\n' + m.END + '\nOther notes.\n'
        updated = m.with_client_links(body, m.client_assets([release(2, '0.1.10')]))
        self.assertTrue(updated.startswith('Changes\n'))
        self.assertTrue(updated.endswith('Other notes.\n'))

    def test_unclosed_legacy_section_still_stops_maintenance(self):
        with self.assertRaisesRegex(ValueError, 'Unclosed'):
            m.with_client_links('Fix\n' + m.START, {})

    def test_incomplete_copy_inside_window_blocks_deletion(self):
        rs = [release(i, '0.1.10' if i in (1, 11) else None) for i in range(1, 12)]
        rs[-1]['assets'].pop()
        with self.assertRaisesRegex(ValueError, 'checksum'):
            m.plan(rs)

    def test_failed_carry_never_deletes(self):
        rs = [release(i, '0.1.10' if i == 1 else None) for i in range(1, 12)]
        with patch.object(m, 'inventory', return_value=rs), patch.object(m, 'preserve_client', side_effect=RuntimeError('download failed')), patch.object(m, 'gh') as gh, patch('sys.argv', ['maintenance', '--apply']):
            with self.assertRaisesRegex(RuntimeError, 'download failed'):
                m.main()
            self.assertFalse(any(call.args[:2] == ('release', 'delete') for call in gh.call_args_list))

    def _run_apply(self, fake):
        with patch.object(m, 'gh', side_effect=fake), patch('sys.argv', ['maintenance', '--apply']), patch('sys.stdout', new=io.StringIO()):
            m.main()

    def test_retry_mismatched_binary_digest_with_metadata_blocks_deletion(self):
        name = 'open-box-android-0.1.10.apk'
        good_bin, good_chk = make_client_files(name, b'valid-apk-payload-0.1.10')
        bad_bin, bad_chk = make_client_files(name, b'tampered-payload-0.1.10!')
        rs = [release(i) for i in range(1, 12)]
        blobs = {}
        attach_client(rs[0], name, good_bin, good_chk, blobs=blobs)
        attach_client(rs[-1], name, bad_bin, bad_chk, blobs=blobs)
        with self.assertRaisesRegex(ValueError, 'digest mismatch'):
            m.plan(rs)
        fake = FakeGitHub(rs, blobs)
        with self.assertRaisesRegex(ValueError, 'digest mismatch'):
            self._run_apply(fake)
        self.assertEqual(len(fake.deleted_tags), 0)

    def test_retry_mismatched_binary_digest_without_api_digest_downloads_and_blocks(self):
        name = 'open-box-android-0.1.10.apk'
        good_bin, good_chk = make_client_files(name, b'valid-apk-payload-0.1.10')
        bad_bin, bad_chk = make_client_files(name, b'tampered-payload-0.1.10!')
        rs = [release(i) for i in range(1, 12)]
        blobs = {}
        attach_client(rs[0], name, good_bin, good_chk, include_digest=False, include_size=False, blobs=blobs)
        attach_client(rs[-1], name, bad_bin, bad_chk, include_digest=False, include_size=False, blobs=blobs)
        fake = FakeGitHub(rs, blobs)
        with self.assertRaisesRegex(ValueError, 'digest mismatch'):
            self._run_apply(fake)
        self.assertEqual(len(fake.deleted_tags), 0)
        self.assertTrue(any(tag == 'v0.1.11' and name in patterns for tag, patterns in fake.downloads))

    def test_retry_mismatched_binary_size_blocks_deletion(self):
        name = 'open-box-android-0.1.10.apk'
        good_bin, good_chk = make_client_files(name, b'valid-apk-payload-0.1.10-full')
        trunc_bin, trunc_chk = make_client_files(name, b'valid-apk')
        rs = [release(i) for i in range(1, 12)]
        blobs = {}
        attach_client(rs[0], name, good_bin, good_chk, include_digest=False, include_size=False, blobs=blobs)
        attach_client(rs[-1], name, trunc_bin, trunc_chk, include_digest=False, include_size=False, blobs=blobs)
        fake = FakeGitHub(rs, blobs)
        with self.assertRaisesRegex(ValueError, 'size mismatch'):
            self._run_apply(fake)
        self.assertEqual(len(fake.deleted_tags), 0)

    def test_retry_mismatched_checksum_content_blocks_deletion(self):
        name = 'open-box-android-0.1.10.apk'
        good_bin, good_chk = make_client_files(name, b'valid-apk-payload-0.1.10')
        # Case A: retained .sha256 has wrong digest inside content, without API digest on .sha256
        wrong_chk = f"{'0' * 64}  {name}\n".encode('utf-8')
        rs = [release(i) for i in range(1, 12)]
        blobs = {}
        attach_client(rs[0], name, good_bin, good_chk, include_digest=True, include_checksum_digest=False, blobs=blobs)
        attach_client(rs[-1], name, good_bin, wrong_chk, include_digest=True, include_checksum_digest=False, blobs=blobs)
        fake = FakeGitHub(rs, blobs)
        with self.assertRaisesRegex(ValueError, 'checksum'):
            self._run_apply(fake)
        self.assertEqual(len(fake.deleted_tags), 0)

        # Case B: retained .sha256 has different filename text and API digest is present
        other_name_chk = f'{hashlib.sha256(good_bin).hexdigest()}  other-name.apk\n'.encode('utf-8')
        rs2 = [release(i) for i in range(1, 12)]
        blobs2 = {}
        attach_client(rs2[0], name, good_bin, good_chk, blobs=blobs2)
        attach_client(rs2[-1], name, good_bin, other_name_chk, blobs=blobs2)
        fake2 = FakeGitHub(rs2, blobs2)
        with self.assertRaisesRegex(ValueError, 'checksum'):
            self._run_apply(fake2)
        self.assertEqual(len(fake2.deleted_tags), 0)

    def test_retry_incomplete_upload_blocks_deletion(self):
        name = 'open-box-android-0.1.10.apk'
        good_bin, good_chk = make_client_files(name, b'valid-apk-payload-0.1.10')

        # Subcase A: binary stuck in 'starter' state on target release
        rs = [release(i) for i in range(1, 12)]
        blobs = {}
        attach_client(rs[0], name, good_bin, good_chk, blobs=blobs)
        attach_client(rs[-1], name, good_bin, good_chk, binary_state='starter', blobs=blobs)
        fake = FakeGitHub(rs, blobs)
        with self.assertRaisesRegex(ValueError, 'Conflicting client asset'):
            self._run_apply(fake)
        self.assertEqual(len(fake.deleted_tags), 0)

        # Subcase B: checksum stuck in 'starter' state on retained release
        rs2 = [release(i) for i in range(1, 12)]
        blobs2 = {}
        attach_client(rs2[0], name, good_bin, good_chk, blobs=blobs2)
        attach_client(rs2[-1], name, good_bin, good_chk, checksum_state='starter', blobs=blobs2)
        fake2 = FakeGitHub(rs2, blobs2)
        with self.assertRaisesRegex(ValueError, 'checksum'):
            self._run_apply(fake2)
        self.assertEqual(len(fake2.deleted_tags), 0)

        # Subcase C: orphan .sha256 without binary on target release
        rs3 = [release(i) for i in range(1, 12)]
        blobs3 = {}
        attach_client(rs3[0], name, good_bin, good_chk, blobs=blobs3)
        attach_client(rs3[-1], name, good_bin, good_chk, include_binary=False, include_checksum=True, blobs=blobs3)
        fake3 = FakeGitHub(rs3, blobs3)
        with self.assertRaisesRegex(ValueError, 'Conflicting client asset'):
            self._run_apply(fake3)
        self.assertEqual(len(fake3.deleted_tags), 0)

    def test_retry_complete_matching_retained_copy_allows_deletion(self):
        name = 'open-box-android-0.1.10.apk'
        good_bin, good_chk = make_client_files(name, b'valid-apk-payload-0.1.10')
        for include_meta in (True, False):
            rs = [release(i) for i in range(1, 12)]
            blobs = {}
            attach_client(rs[0], name, good_bin, good_chk, include_digest=include_meta, include_size=include_meta, blobs=blobs)
            attach_client(rs[-1], name, good_bin, good_chk, include_digest=include_meta, include_size=include_meta, blobs=blobs)
            fake = FakeGitHub(rs, blobs)
            self._run_apply(fake)
            self.assertEqual(fake.deleted_tags, ['v0.1.1'])
            self.assertEqual(len(fake.releases), 10)
            self.assertIn(name, {a['name'] for a in fake._by_tag('v0.1.11')['assets']})

    def test_initial_carry_uses_unified_verifier_without_api_digest_and_blocks_corrupt_upload(self):
        name = 'open-box-android-0.1.10.apk'
        good_bin, good_chk = make_client_files(name, b'valid-apk-payload-0.1.10')

        # Corrupt upload without API digest: verifier downloads uploaded file back and blocks deletion
        rs_bad = [release(i) for i in range(1, 12)]
        blobs_bad = {}
        attach_client(rs_bad[0], name, good_bin, good_chk, include_digest=False, blobs=blobs_bad)
        fake_bad = FakeGitHub(rs_bad, blobs_bad, upload_include_digest=False, upload_corrupt_name=name)
        with self.assertRaisesRegex(ValueError, 'digest mismatch'):
            self._run_apply(fake_bad)
        self.assertEqual(len(fake_bad.deleted_tags), 0)

        # Clean upload without API digest: verifier downloads back, confirms match, deletes old release
        rs_ok = [release(i) for i in range(1, 12)]
        blobs_ok = {}
        attach_client(rs_ok[0], name, good_bin, good_chk, include_digest=False, blobs=blobs_ok)
        fake_ok = FakeGitHub(rs_ok, blobs_ok, upload_include_digest=False)
        self._run_apply(fake_ok)
        self.assertEqual(fake_ok.deleted_tags, ['v0.1.1'])
        self.assertEqual(len(fake_ok.releases), 10)

    def test_standalone_retained_client_corrupt_checksum_blocks_deletion(self):
        old_name = 'open-box-android-0.1.9.apk'
        new_name = 'open-box-android-0.1.10.apk'
        old_bin, old_chk = make_client_files(old_name, b'old-valid-apk-0.1.9')
        new_bin, _ = make_client_files(new_name, b'new-valid-apk-0.1.10')
        bad_new_chk = f"{'f' * 64}  {new_name}\n".encode('utf-8')
        rs = [release(i) for i in range(1, 12)]
        blobs = {}
        attach_client(rs[0], old_name, old_bin, old_chk, blobs=blobs)
        attach_client(rs[-1], new_name, new_bin, bad_new_chk, blobs=blobs)
        fake = FakeGitHub(rs, blobs)
        with self.assertRaisesRegex(ValueError, 'checksum'):
            self._run_apply(fake)
        self.assertEqual(len(fake.deleted_tags), 0)


if __name__ == '__main__':
    unittest.main()
