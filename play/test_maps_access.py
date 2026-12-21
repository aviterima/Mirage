"""Offline tests. No real keys, sockets or project access required."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("maps_check", Path(__file__).with_name("check-maps-access.py"))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)
FAKE = "AIza" + "Z" * 35
LIVE = ["--private-live-check"]
OK = (200, {"status": "OK", "routes": [{"summary": "private-test-result"}]})
BLOCKED = (200, {"status": "REQUEST_DENIED", "error_message":
                 "This IP, site or mobile application is not authorized to use this API key."})


class AccessTest(unittest.TestCase):
    def setUp(self):
        env = patch.dict(check.os.environ, {"MIRAGE_PLAY_MAPS_API_KEY": FAKE}, clear=True)
        env.start()
        self.addCleanup(env.stop)
        network = patch.object(check.http.client, "HTTPSConnection")
        self.client = network.start()
        self.addCleanup(network.stop)

    def run_check(self, args=LIVE):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            status = check.main(args)
        self.assertNotIn(FAKE, out.getvalue())
        self.assertNotIn("private-test-result", out.getvalue())
        return status

    def test_explicit_opt_in_and_dedicated_key_required(self):
        for args in ([], ["--help"], LIVE + [FAKE]):
            self.assertEqual(self.run_check(args), 2)
        check.os.environ.clear()
        check.os.environ["MAPS_API_KEY"] = FAKE
        self.assertEqual(self.run_check(), 2)
        check.os.environ["MIRAGE_PLAY_MAPS_API_KEY"] = "malformed\nvalue"
        self.assertEqual(self.run_check(), 2)
        check.os.environ["MIRAGE_PLAY_MAPS_API_KEY"] = FAKE
        self.assertEqual(self.run_check(), 2)
        self.client.assert_not_called()

    def test_three_positive_and_three_unauthorized_requests(self):
        responses = [
            OK, BLOCKED,
            (200, {"status": "OK", "results": [{"place_id": "sample"}]}), BLOCKED,
            (200, {"places": [{"id": "sample"}]}),
            (403, {"error": {"status": "PERMISSION_DENIED", "details": [
                {"reason": "API_KEY_ANDROID_APP_BLOCKED"}]}}),
        ]
        conn = self.client.return_value
        def reply():
            status, body = responses.pop(0)
            response = unittest.mock.Mock(status=status)
            response.read.return_value = json.dumps(body).encode()
            return response
        conn.getresponse.side_effect = reply
        self.assertEqual(self.run_check(), 0)
        self.assertEqual(conn.close.call_count, 6)
        self.assertEqual([c.args[0] for c in self.client.call_args_list],
                         ["maps.googleapis.com"] * 4 + ["places.googleapis.com"] * 2)
        for index, call in enumerate(conn.request.call_args_list):
            method, path = call.args
            headers = call.kwargs["headers"]
            self.assertEqual(method, "GET" if index < 4 else "POST")
            self.assertIn(["/directions/", "/geocode/", "places:searchText"][index // 2], path)
            self.assertEqual(FAKE in path, index < 4)
            self.assertEqual(headers.get("X-Goog-Api-Key") == FAKE, index >= 4)
            for name, value in check.IDENTITY.items():
                expected = "invalid.example.unapproved" if index % 2 and name == "X-Android-Package" else value
                self.assertEqual(headers.get(name), expected)
        self.assertRegex(check.IDENTITY["X-Android-Cert"], "^[A-F0-9]{40}$")

    def test_places_general_denial_needs_both_matching_controls(self):
        yes = (200, {"places": [{"id": "fixture"}]})
        no = (403, {"error": {"status": "PERMISSION_DENIED", "details": [
            {"@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": "ACCESS_DENIED"}]}})
        with patch.object(check, "SERVICES", ("places",)):
            with patch.object(check, "request", side_effect=[yes, no, yes]) as send:
                self.assertEqual(self.run_check(), 0)
                self.assertEqual([c.args for c in send.call_args_list],
                                 [("places", FAKE, flag) for flag in (True, False, True)])
            for control in [no, (429, {}), (200, {}), TimeoutError(FAKE)]:
                with patch.object(check, "request", side_effect=[yes, no, control]):
                    self.assertEqual(self.run_check(), 1)
            with patch.object(check, "request", side_effect=[no]) as send:
                self.assertEqual(self.run_check(), 1)
                self.assertEqual(send.call_count, 1)

    def test_places_other_failures_and_unrestricted_keys_still_block_signing(self):
        yes = (200, {"places": [{"id": "fixture"}]})
        with patch.object(check, "SERVICES", ("places",)):
            for reason in ("BILLING_DISABLED", "API_KEY_INVALID", "QUOTA_EXCEEDED", "SERVICE_DISABLED", None):
                error = (403, {"error": {"status": "PERMISSION_DENIED", "details": [
                    {"@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": reason}]}})
                with patch.object(check, "request", side_effect=[yes, error, yes]) as send:
                    self.assertEqual(self.run_check(), 1)
                    self.assertEqual(send.call_count, 2)
            for other in [yes, (403, {}), (200, {}), (401, {}), (429, {})]:
                with patch.object(check, "request", side_effect=[yes, other, yes]):
                    self.assertEqual(self.run_check(), 1)

    def test_unrestricted_and_unrelated_errors_do_not_pass(self):
        for result in [OK, (403, {}), (429, {}), (200, {"status": "REQUEST_DENIED"}),
                       (200, {"status": "OVER_QUERY_LIMIT"}), (403, {"error": {
                           "status": "PERMISSION_DENIED", "details": [{"reason": "API_KEY_INVALID"}]}})]:
            with patch.object(check, "request", side_effect=[OK, result]) as send:
                self.assertEqual(self.run_check(), 1)
                self.assertEqual(send.call_count, 2)

    def test_failed_positive_stops_without_retry_or_redirect(self):
        for result in [BLOCKED, (200, {}), (302, {}), (500, {}), TimeoutError(FAKE)]:
            with patch.object(check, "request", side_effect=[result]) as send:
                self.assertEqual(self.run_check(), 1)
                self.assertEqual(send.call_count, 1)

    def test_transport_failure_closes_without_logging_secret(self):
        conn = self.client.return_value
        conn.request.side_effect = OSError(FAKE)
        self.assertEqual(self.run_check(), 1)
        conn.close.assert_called_once()
        self.assertEqual(conn.request.call_count, 1)


if __name__ == "__main__":
    unittest.main()
