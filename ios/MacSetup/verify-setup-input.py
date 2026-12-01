#!/usr/bin/env python3
from datetime import datetime, timezone
from hashlib import sha256
import json
from pathlib import Path
import sys


def verify(ipa, receipt, source, version):
    expected = {"schema": 1, "version": version, "method": "release-testing", "bundle_identifier": "com.mirage.iphone",
                "native_device_bridge_verified": True, "signature_verified": True, "source_commit": source}
    if any(type(receipt.get(k)) is not type(v) or receipt[k] != v for k, v in expected.items()):
        raise ValueError("Requires a verified recipient-registered Mirage build from this source revision.")
    if datetime.fromisoformat(receipt['profile_expires_utc']) <= datetime.now(timezone.utc):
        raise ValueError("The recipient's iOS provisioning profile expired.")
    if not 0 < ipa.stat().st_size == receipt.get('ipa_bytes') <= 128 * 1024 * 1024:
        raise ValueError("Incorrect IPA size.")
    if sha256(ipa.read_bytes()).hexdigest() != receipt.get('ipa_sha256'):
        raise ValueError("The IPA changed after Apple's signing validation.")


if __name__ == '__main__':
    verify(Path(sys.argv[1]), json.loads(Path(sys.argv[2]).read_text()), sys.argv[3], sys.argv[4])
