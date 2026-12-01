import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
import zipfile


IOS = Path(__file__).resolve().parents[2]

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


setup = load('verify_setup_input', IOS / 'MacSetup/verify-setup-input.py')
delivery = load('setup_delivery', IOS / 'scripts/deliver-private-package.py')


class SetupPackageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.ipa = self.root / 'Mirage.ipa'
        self.ipa.write_bytes(b'synthetic test payload')
        self.receipt = {'schema': 1, 'version': '0.3.0', 'method': 'release-testing', 'bundle_identifier': 'com.mirage.iphone',
                        'source_commit': 'a' * 40, 'native_device_bridge_verified': True,
                        'signature_verified': True, 'profile_expires_utc': '2099-01-01T00:00:00+00:00',
                        'ipa_bytes': self.ipa.stat().st_size, 'ipa_sha256': hashlib.sha256(self.ipa.read_bytes()).hexdigest()}

    def test_requires_matching_recipient_build(self):
        setup.verify(self.ipa, self.receipt, 'a' * 40, '0.3.0')
        for overrides in ({'method': 'app-store-connect'}, {'version': '0.1.0'}, {'signature_verified': 1}, {'ipa_sha256': 'f' * 64},
                          {'source_commit': 'b' * 40}, {'profile_expires_utc': '2001-01-01T00:00:00+00:00'}):
            with self.subTest(overrides=overrides), self.assertRaises(ValueError):
                setup.verify(self.ipa, dict(self.receipt, **overrides), 'a' * 40, '0.3.0')

    def test_private_transfer_binds_both_signed_packages(self):
        package = self.root / 'Prepare-This-iPhone.zip'
        with zipfile.ZipFile(package, 'w') as archive:
            archive.write(self.ipa, 'Prepare This iPhone.app/Contents/Resources/Mirage.ipa')
        mac = {'schema': 1, 'mode': 'signed-release-testing', 'source_commit': 'a' * 40,
               'mac_signature_verified': True, 'notarized_and_stapled': True, 'package_bytes': package.stat().st_size,
               'package_sha256': hashlib.sha256(package.read_bytes()).hexdigest()}
        path = self.root / 'mac-validation.json'
        path.write_text(json.dumps(mac))
        self.assertEqual(delivery.verified_mac_setup(self.root, self.receipt), package)
        with self.assertRaises(delivery.ValidationError):
            delivery.verified_mac_setup(self.root, dict(self.receipt, ipa_sha256='bad'))
        path.write_text(json.dumps(dict(mac, notarized_and_stapled=False)))
        with self.assertRaises(delivery.ValidationError):
            delivery.verified_mac_setup(self.root, self.receipt)
