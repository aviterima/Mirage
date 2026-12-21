"""Offline tests for the owner-run setup. No real credentials or CLI calls."""
import contextlib
import io
import json
import unittest
from unittest.mock import Mock, patch

import setup_play_key as setup


PROJECT = "test-project"
FAKE = b"AIza" + b"x" * 35
ENABLED = "\n".join(sorted(setup.SERVICES | {"apikeys.googleapis.com"})).encode()
EXISTS = (setup.SECRET + "\t2026-12-21\n").encode()
NAME = "projects/123/locations/global/keys/" + setup.KEY_ID
FOUND = json.dumps([{"name": NAME, "displayName": setup.LABEL}]).encode()


def metadata(signer=setup.SIGNER):
    app = {"packageName": setup.PACKAGE, "sha1Fingerprint": signer}
    return json.dumps({"name": NAME, "displayName": setup.LABEL, "restrictions": {
        "androidKeyRestrictions": {"allowedApplications": [app]},
        "apiTargets": [{"service": service} for service in setup.SERVICES]}}).encode()


class KeySetupTest(unittest.TestCase):
    def attempt(self, responses, sync=False, error=None):
        output = io.StringIO()
        replies = [Mock(returncode=0, stdout=r) if isinstance(r, bytes) else r for r in responses]
        with patch.object(setup.shutil, "which", return_value="/fake/gh"), \
             patch.object(setup.subprocess, "run", side_effect=replies) as run, \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            if error:
                with self.assertRaisesRegex(setup.Stop, error) as stopped:
                    setup.run(PROJECT, sync)
                self.assertNotIn(FAKE.decode(), str(stopped.exception))
            else:
                setup.run(PROJECT, sync)
        self.assertNotIn(FAKE.decode(), output.getvalue())
        self.assertEqual(run.call_count, len(replies))
        commands = []
        for call in run.call_args_list:
            argv = call.args[0]
            self.assertNotIn(FAKE.decode(), " ".join(argv))
            self.assertEqual(call.kwargs["input"], FAKE if argv[:3] == ["gh", "secret", "set"] else b"")
            if argv[0] == "gcloud":
                self.assertIn("--project=" + PROJECT, argv)
            else:
                self.assertEqual(argv[-4:], ["--app", "actions", "--repo", "github.com/aviterima/Mirage"])
            commands.append(argv)
        return commands

    def test_setup_uses_existing_github_access_only(self):
        for available, signed_in in ((False, False), (True, False), (True, True)):
            with patch.object(setup.shutil, "which", return_value=available), \
                 patch.object(setup, "command", side_effect=None if signed_in else setup.Stop("no login")), \
                 patch.object(setup, "run") as run, contextlib.redirect_stdout(io.StringIO()):
                setup.main([PROJECT, "--setup"])
                run.assert_called_once_with(PROJECT, signed_in)

    def test_reject_other_apps_extra_apis_and_ambiguous_names(self):
        for key in ("app", "api"):
            doc = json.loads(metadata())
            rules = doc["restrictions"]
            if key == "app":
                rules["androidKeyRestrictions"]["allowedApplications"].append({"packageName": "invalid.example"})
            else:
                rules["apiTargets"].append({"service": "extra.example"})
            self.attempt([b"", ENABLED, FOUND, json.dumps(doc).encode()], True, "restrictions could not")
        self.attempt([ENABLED, FOUND.replace(setup.KEY_ID.encode(), b"old-mobile")], False, "similarly named")

    def test_new_cloud_only_never_reads_key(self):
        calls = self.attempt([ENABLED, b"[]", b"", metadata()])
        self.assertEqual([a[3] for a in calls[1:]], ["list", "create", "describe"])
        self.assertIn("--allowed-application=sha1_fingerprint=" + setup.SIGNER +
                      ",package_name=com.erikaai.mirage", calls[2])
        self.assertEqual({s for s in calls[2] if s.startswith("--api-target=")},
                         {"--api-target=service=" + s for s in setup.SERVICES})

    def test_existing_exact_key_is_reused(self):
        calls = self.attempt([ENABLED, FOUND, metadata()])
        self.assertEqual([a[3] for a in calls[1:]], ["list", "describe"])

    def test_missing_service_stops_before_creation(self):
        for missing in ENABLED.splitlines():
            calls = self.attempt([ENABLED.replace(missing, b"")], error="No services were enabled")
            self.assertEqual(calls[0][:4], ["gcloud", "services", "list", "--enabled"])

    def test_wrong_signer_never_reads_or_saves_key(self):
        self.attempt([b"", ENABLED, FOUND, metadata("0" * 40)], True, "restrictions could not")

    def test_no_overwrite_before_or_during_setup(self):
        self.attempt([EXISTS], True, "already lists")
        self.attempt([b"", ENABLED, FOUND, metadata(), EXISTS], True, "added during setup")

    def test_new_key_to_github_via_stdin_only(self):
        calls = self.attempt([b"", ENABLED, b"[]", b"", metadata(), b"", FAKE + b"\n", b"", EXISTS], True)
        self.assertEqual(calls[6][3:5], ["get-key-string", setup.KEY_ID])
        self.assertEqual(calls[7][:4], ["gh", "secret", "set", "MIRAGE_PLAY_MAPS_API_KEY"])
        self.assertEqual(calls[8][:3], ["gh", "secret", "list"])

    def test_no_empty_write_or_error_disclosure(self):
        before = [b"", ENABLED, FOUND, metadata(), b""]
        self.attempt(before + [b""], True, "Unexpected key format")
        self.attempt(before + [FAKE, Mock(returncode=1, stdout=FAKE, stderr=FAKE)], True, "write failed")


if __name__ == "__main__":
    unittest.main()
