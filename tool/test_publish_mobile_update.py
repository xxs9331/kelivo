"""Publisher checks without network calls, cloud credentials or uploads."""
import hashlib
import io
import pathlib
import subprocess
import tempfile
import unittest
import urllib.error
from unittest.mock import patch

import publish_mobile_update as publisher


class PublicResponse(io.BytesIO):
    def __init__(self, data, url=None):
        super().__init__(data)
        self.url = url or publisher.OSS_BASE_URL + 'release.apk'

    def geturl(self):
        return self.url


class PublisherTest(unittest.TestCase):
    def setUp(self):
        self.payload = b'synthetic APK'
        self.metadata = {'latest': {
            'sizeBytes': len(self.payload),
            'sha256': hashlib.sha256(self.payload).hexdigest(),
        }}

    def test_public_download_integrity_and_missing_object(self):
        with patch.object(publisher.urllib.request, 'urlopen', return_value=PublicResponse(self.payload)):
            self.assertTrue(publisher.verify_oss_release('release.apk', self.metadata))
        for bad in (b'', b'wrong bytes', self.payload + b'extra'):
            with patch.object(publisher.urllib.request, 'urlopen', return_value=PublicResponse(bad)):
                with self.assertRaises(ValueError):
                    publisher.verify_oss_release('release.apk', self.metadata)
        with patch.object(publisher.urllib.request, 'urlopen', side_effect=urllib.error.HTTPError('url', 404, 'missing', {}, None)):
            self.assertFalse(publisher.verify_oss_release('release.apk', self.metadata))
        with patch.object(publisher.urllib.request, 'urlopen', side_effect=urllib.error.HTTPError('url', 403, 'private', {}, None)):
            with self.assertRaises(urllib.error.HTTPError):
                publisher.verify_oss_release('release.apk', self.metadata)

    def test_upload_never_passes_keys_in_arguments_and_reuses_verified_files(self):
        with patch.object(publisher, 'verify_oss_release', side_effect=[False, True]), \
             patch.object(pathlib.Path, 'is_file', return_value=True), \
             patch.object(publisher.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)) as run:
            publisher.upload_oss(pathlib.Path('/tmp/release.apk'), 'release.apk', self.metadata)
            command = run.call_args.args[0]
            self.assertIn('xxs-apk', command)
            self.assertIn('updates/release.apk', command)
            self.assertIn('--forbid-overwrite=true', command)
            self.assertNotIn('--access-key-secret', command)
        with patch.object(publisher, 'verify_oss_release', return_value=True), patch.object(publisher.subprocess, 'run') as run:
            publisher.upload_oss(pathlib.Path('/tmp/release.apk'), 'release.apk', self.metadata)
            run.assert_not_called()

    def test_object_names_with_plus_use_percent_encoded_download_urls(self):
        url = publisher.OSS_BASE_URL + 'release%2B90.apk'
        with patch.object(publisher.urllib.request, 'urlopen', return_value=PublicResponse(self.payload, url)) as get:
            self.assertTrue(publisher.verify_oss_release('release+90.apk', self.metadata))
            get.assert_called_once_with(url, timeout=30)

    def test_staging_streams_bytes_through_selected_ssh_client(self):
        with tempfile.TemporaryDirectory() as temp:
            source = pathlib.Path(temp) / 'manifest.json'
            source.write_bytes(self.payload)
            with patch.object(publisher.subprocess, 'run') as run:
                publisher.stage_file(source, '.incoming-104.json')
                self.assertEqual(run.call_args.args[0][:-1], publisher.SSH)
                self.assertIn('/.incoming-104.json', run.call_args.args[0][-1])
                self.assertIn('stdin', run.call_args.kwargs)
                self.assertTrue(run.call_args.kwargs['check'])

    def test_failed_or_private_upload_does_not_publish_manifest(self):
        metadata = {'latest': {'build': 90, 'sha256': 'a' * 64}}
        with patch.object(publisher, 'release_metadata', return_value=('release.apk', metadata)), \
             patch.object(publisher, 'upload_oss', side_effect=RuntimeError('upload failed')), \
             patch.object(publisher.subprocess, 'run') as run:
            with self.assertRaisesRegex(RuntimeError, 'upload failed'):
                publisher.publish(pathlib.Path('/tmp/release.apk'), 'notes')
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.args[0][0], 'ssh')

    def test_metadata_enforces_package_signature_and_bootstrap_url(self):
        badging = "package: name='com.psyche.kelivo.sync' versionCode='90' versionName='1.3.1'"
        signature = 'Signer #1 certificate SHA-256 digest: ' + publisher.CERTIFICATE
        with tempfile.TemporaryDirectory() as temp:
            apk = pathlib.Path(temp) / 'release.apk'
            apk.write_bytes(self.payload)
            for bootstrap, base in ((False, publisher.OSS_BASE_URL), (True, publisher.BASE_URL)):
                with patch.object(publisher.subprocess, 'check_output', side_effect=[badging, signature]):
                    filename, data = publisher.release_metadata(apk, 'notes', bootstrap)
                    expected = filename if bootstrap else publisher.urllib.parse.quote(filename, safe='')
                    self.assertEqual(data['latest']['downloads']['android'], base + expected)
                    self.assertEqual(data['latest']['sha256'], self.metadata['latest']['sha256'])
            with patch.object(publisher.subprocess, 'check_output', side_effect=[badging, signature.replace(publisher.CERTIFICATE, 'b' * 64)]):
                with self.assertRaisesRegex(ValueError, 'signature'):
                    publisher.release_metadata(apk, 'notes')


if __name__ == '__main__':
    unittest.main()
