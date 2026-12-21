"""Offline checks for release isolation. All credentials and bundle fixtures are synthetic."""
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from zipfile import ZipFile


FAKE_PLAY = "AIza" + "P" * 35
FAKE_DEBUG = "AIza" + "D" * 35


class ReleaseConfigurationTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.play = self.root / "play"
        self.play.mkdir()
        for name in ("check-preview.py", "assemble-preview.sh"):
            shutil.copy(Path(__file__).with_name(name), self.play)
        self.config = self.root / "android/app/build/generated/source/buildConfig/release/com/mirage/spike/BuildConfig.java"
        self.config.parent.mkdir(parents=True)
        (self.play / "privacy.html").write_bytes(b"offline policy fixture")
        self.bundle = self.root / "fixture.aab"

    def check(self, env, compiled=FAKE_PLAY, manifest=FAKE_PLAY, version=49, checkout="false"):
        self.config.write_text(f'''APPLICATION_ID = "com.erikaai.mirage";
VERSION_NAME = "0.20.0";
VERSION_CODE = {version};
PLAY_CHECKOUT = {checkout};
EXPERIMENTAL_LANGUAGE_MODEL = false;
String MAPS_API_KEY = "{compiled}";
String MIRAGE_API_BASE = "";
''')
        with ZipFile(self.bundle, "w") as archive:
            archive.writestr("base/manifest/AndroidManifest.xml", (
                "com.erikaai.mirage android.permission.FOREGROUND_SERVICE_LOCATION "
                "android.permission.FOREGROUND_SERVICE_MICROPHONE " + manifest).encode())
            archive.writestr("base/assets/mirage_privacy.html", b"offline policy fixture")
            archive.writestr("base/assets/model-en-us/am/final.mdl", b"offline model fixture")
            elf = bytearray(120)
            elf[:6] = b"\x7fELF\x02\x01"
            struct.pack_into("<Q", elf, 32, 64)
            struct.pack_into("<HH", elf, 54, 56, 1)
            struct.pack_into("<IIQQQQQQ", elf, 64, 1, 0, 0, 0, 0, 0, 0, 16384)
            for abi in ("arm64-v8a", "x86_64"):
                archive.writestr(f"base/lib/{abi}/liblitertlm_jni.so", elf)
        result = subprocess.run([sys.executable, self.play / "check-preview.py", self.bundle],
                                env=env, capture_output=True, text=True)
        for value in (FAKE_PLAY, FAKE_DEBUG):
            self.assertNotIn(value, result.stdout + result.stderr)
        return result.returncode

    def test_isolated_validation_is_empty_only(self):
        env = {"MIRAGE_ISOLATED_TEST_ONLY": "true"}
        self.assertEqual(self.check(env, "", ""), 0)
        for name in ("MAPS_API_KEY", "MIRAGE_PLAY_MAPS_API_KEY", "MIRAGE_API_BASE"):
            self.assertNotEqual(self.check({**env, name: FAKE_PLAY}, "", ""), 0)
        self.assertNotEqual(self.check(env, "", FAKE_DEBUG), 0)

    def test_release_key_must_match_both_locations(self):
        env = {"MIRAGE_PLAY_MAPS_API_KEY": FAKE_PLAY}
        self.assertEqual(self.check(env), 0)
        self.assertNotEqual(self.check({}), 0)
        self.assertNotEqual(self.check({"MAPS_API_KEY": FAKE_DEBUG}), 0)
        self.assertNotEqual(self.check({**env, "MAPS_API_KEY": FAKE_PLAY}), 0)
        for key in ("", FAKE_DEBUG, FAKE_DEBUG + " " + FAKE_PLAY):
            self.assertNotEqual(self.check(env, manifest=key), 0)
            self.assertNotEqual(self.check(env, compiled=key), 0)
        self.assertNotEqual(self.check(env, version=48), 0)
        self.assertNotEqual(self.check(env, checkout="true"), 0)

    def test_private_assembly_handles_only_unambiguous_mobile_pastes(self):
        key = self.root / "fake.p12"
        key.touch()
        # Stop inside a fake Gradle. No network requests or signing operations.
        (self.root / "android/gradlew").write_text(
            '[[ "$MIRAGE_PLAY_MAPS_API_KEY" == "' + FAKE_PLAY + '" ]] || exit 42\nexit 43\n')
        signer = self.root / "jarsigner"
        signer.write_text("#!/bin/sh\nexit 44\n")
        signer.chmod(0o700)
        env = {"PATH": str(self.root) + os.pathsep + os.defpath,
               "MIRAGE_UPLOAD_KEYSTORE": str(key), "MIRAGE_UPLOAD_ALIAS": "test",
               "MIRAGE_DIRECT_PREVIEW": "1", "MIRAGE_VERIFY_DIRECT_ACCESS": "1"}
        wrapped = FAKE_PLAY[:19] + "\r\n  " + FAKE_PLAY[19:]
        for value in (FAKE_PLAY, wrapped, 'keyString: "' + wrapped + '"', "'" + FAKE_PLAY + "'"):
            result = subprocess.run(["bash", "-x", self.play / "assemble-preview.sh"],
                                    capture_output=True, text=True,
                                    env={**env, "MIRAGE_PLAY_MAPS_API_KEY": value})
            self.assertNotIn(FAKE_PLAY, result.stdout + result.stderr)
            self.assertEqual(result.returncode, 43)
        for value in (FAKE_PLAY[:-1], FAKE_PLAY + FAKE_DEBUG, FAKE_PLAY + "'", "extra " + FAKE_PLAY):
            result = subprocess.run(["bash", "-x", self.play / "assemble-preview.sh"],
                                    capture_output=True, text=True,
                                    env={**env, "MIRAGE_PLAY_MAPS_API_KEY": value})
            self.assertIn("Invalid Play Maps key format", result.stderr)
            for secret in (FAKE_PLAY, FAKE_DEBUG):
                self.assertNotIn(secret, result.stdout + result.stderr)
            self.assertEqual(result.returncode, 1)

    def test_no_live_requests_without_opt_in_and_no_signing_after_denial(self):
        # Fake build and access endpoints. No SDK, keystore, network or signing tools used.
        key = self.root / "fake.p12"
        key.touch()
        (self.root / "android/gradlew").write_text(
            "mkdir -p app/build/outputs/bundle/release\n"
            "echo fixture > app/build/outputs/bundle/release/app-release.aab\n")
        (self.play / "check-preview.py").write_text("pass\n")
        (self.play / "check-maps-access.py").write_text(
            "import sys\nassert sys.argv[1:] == ['--private-live-check']\n"
            "open('attempted', 'w').close()\nraise SystemExit(1)\n")
        signer = self.root / "jarsigner"
        signer.write_text("#!/bin/sh\ntouch signed\nexit 1\n")
        signer.chmod(0o700)
        env = {"PATH": str(self.root) + os.pathsep + os.defpath,
               "MIRAGE_UPLOAD_KEYSTORE": str(key), "MIRAGE_UPLOAD_ALIAS": "test",
               "MIRAGE_PLAY_MAPS_API_KEY": FAKE_PLAY, "MIRAGE_DIRECT_PREVIEW": "1"}
        for opt in ("0", "1"):
            env["MIRAGE_VERIFY_DIRECT_ACCESS"] = opt
            result = subprocess.run(["bash", self.play / "assemble-preview.sh"],
                                    capture_output=True, text=True, env=env)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual((self.root / "android/attempted").exists(), opt == "1")
            self.assertFalse((self.root / "android/signed").exists())
            self.assertNotIn(FAKE_PLAY, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
