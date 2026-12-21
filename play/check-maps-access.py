"""Optional direct-API check for the Mirage Play preview.

Only run on an authorized private machine, with the dedicated restricted key
in MIRAGE_PLAY_MAPS_API_KEY. Up to seven Google requests may incur charges.
No redirects, retries, device locations, response logs or credentials in output.
This checks for rejection of a mismatched package. It cannot attest a real installation,
validate Maps SDK tiles, or prove resistance to impersonated headers.
"""
import http.client
import json
import os
import re
import sys
from urllib.parse import urlencode


IDENTITY = {
    "X-Android-Package": "com.erikaai.mirage",
    "X-Android-Cert": "590AC382A1B197C969B17A1120B053CD86E18BD5",
}
SERVICES = ("directions", "geocode", "places")
PUBLIC_PLACE = "Heard Museum, Phoenix, AZ"


def request(service, key, correct_package):
    headers = dict(IDENTITY)
    if not correct_package:
        headers["X-Android-Package"] = "invalid.example.unapproved"
    if service == "places":
        host = "places.googleapis.com"
        path = "/v1/places:searchText"
        headers.update({"X-Goog-Api-Key": key, "X-Goog-FieldMask": "places.id",
                        "Content-Type": "application/json"})
        body = json.dumps({"textQuery": PUBLIC_PLACE, "pageSize": 1}).encode()
    else:
        host = "maps.googleapis.com"
        params = {"address": PUBLIC_PLACE} if service == "geocode" else {
            "origin": "33.4666,-112.0727", "destination": "33.4726,-112.0723"}
        path = f"/maps/api/{service}/json?" + urlencode(dict(params, key=key))
        body = None

    conn = http.client.HTTPSConnection(host, timeout=12)
    try:
        conn.request("POST" if body else "GET", path, body=body, headers=headers)
        response = conn.getresponse()
        if response.status not in (200, 403):
            return response.status, {}
        return response.status, json.loads(response.read(1024 * 1024))
    finally:
        conn.close()


def accepted(service, code, data):
    if code != 200 or not isinstance(data, dict) or "error" in data:
        return False
    if service != "places" and data.get("status") != "OK":
        return False
    items = data.get({"directions": "routes", "geocode": "results", "places": "places"}[service])
    return isinstance(items, list) and bool(items) and isinstance(items[0], dict) and bool(items[0])


def identity_denied(service, code, data):
    # A generic 403, billing issue, invalid key or exhausted quota is inconclusive.
    if not isinstance(data, dict):
        return False
    error = data.get("error", {})
    if code == 403 and isinstance(error, dict) and error.get("status") == "PERMISSION_DENIED":
        return any(isinstance(detail, dict) and detail.get("reason") == "API_KEY_ANDROID_APP_BLOCKED"
                   for detail in error.get("details", []))
    if service != "places" and code in (200, 403) and data.get("status") == "REQUEST_DENIED":
        message = str(data.get("error_message", "")).lower()
        return ("this ip, site or mobile application is not authorized to use this api key" in message
                or ("requests from this android client application" in message and "blocked" in message))
    return False


def places_access_denied(code, data):
    # Places can use google.rpc.ErrorInfo ACCESS_DENIED instead of a
    # package-specific reason. This response alone never passes the check.
    if code != 403 or not isinstance(data, dict):
        return False
    error = data.get("error")
    if not isinstance(error, dict) or error.get("status") != "PERMISSION_DENIED":
        return False
    reasons = [item.get("reason") for item in error.get("details", [])
               if isinstance(item, dict) and item.get("@type") == "type.googleapis.com/google.rpc.ErrorInfo"]
    return reasons == ["ACCESS_DENIED"]


def main(args):
    if args != ["--private-live-check"]:
        print("No requests made. Only use --private-live-check on an authorized private runner.")
        return 2
    key = os.environ.get("MIRAGE_PLAY_MAPS_API_KEY", "")
    if not re.fullmatch(r"AIza[A-Za-z0-9_-]{35}", key) or key == os.getenv("MAPS_API_KEY"):
        print("Missing, reused or malformed MIRAGE_PLAY_MAPS_API_KEY. No requests made.")
        return 2
    for service in SERVICES:
        try:
            if not accepted(service, *request(service, key, True)):
                print(service, "failed the Play identity check. Check access and quotas privately.")
                return 1
            result = request(service, key, False)
            if service == "places" and places_access_denied(*result):
                # Same key, host, certificate, request and query. Change ONLY
                # the package back to the Play app. Guard against a service
                # failure, bad key or account suspension during the test.
                if not accepted(service, *request(service, key, True)):
                    print("places failed the final Play control. Hold distribution.")
                    return 1
                print("places accepted Play, denied the other package and accepted Play again.")
                continue
            if not identity_denied(service, *result):
                print(service, "accepted a request for a different package. Hold distribution." if accepted(service, *result)
                      else "did not confirm an Android identity restriction. Hold distribution.")
                return 1
            print(service, "accepted Play identity and rejected the wrong package.")
        except Exception:
            # Transport and JSON errors may contain a URL, key or response body.
            print(service, "could not be verified. Hold distribution.")
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
