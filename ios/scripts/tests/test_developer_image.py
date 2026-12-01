"""Exercise the wired-device selection and mount verification with synthetic records."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "prepare-developer-image.sh"
PHONE = "00000000-0000000000000001"


def row(udid=PHONE, *, wired=True, trusted=True, ready=False):
    return {
        "hardwareProperties": {"udid": udid},
        "connectionProperties": {
            "transportType": "wired" if wired else "localNetwork",
            "pairingState": "paired" if trusted else "unpaired",
        },
        "deviceProperties": {"ddiServicesAvailable": ready},
    }


class DeveloperImageTests(unittest.TestCase):
    def run_fixture(self, before, after):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            for name, devices in (("before", before), ("after", after)):
                (base / name).write_text(json.dumps({"result": {"devices": devices}}))
            # macOS runs the real plutil. Other hosts substitute only typed JSON extraction.
            (base / "extract.py").write_text("""
import json, sys
try:
    key, expected, path = sys.argv[1:]
    with open(path) as stream: value = json.load(stream)
    for step in key.split('.'):
        value = value[int(step) if isinstance(value, list) else step]
    kind = {list: 'array', str: 'string', bool: 'bool'}[type(value)]
    if expected != kind: sys.exit(1)
    print(len(value) if kind == 'array' else str(value).lower() if kind == 'bool' else value)
except (KeyError, IndexError, ValueError):
    sys.exit(1)
""")
            command = r'''
source "$1"
fixture_dir=$2
extractor=$3
if [[ "$(uname -s)" != Darwin ]]; then
  plist_value() { "$extractor" "$fixture_dir/extract.py" "$@"; }
fi
refresh_devices() {
  if [[ -f "$fixture_dir/mounted" ]]; then cp "$fixture_dir/after" "$1"; else cp "$fixture_dir/before" "$1"; fi
}
mount_image() { echo "$1" > "$fixture_dir/mounted"; }
sleep() { :; }
prepare_image "$4" "$fixture_dir/current"
'''
            completed = subprocess.run(["bash", "-c", command, "_", str(SCRIPT), directory,
                                        sys.executable, PHONE], capture_output=True)
            selected = base / "mounted"
            return completed.returncode, selected.read_text().strip() if selected.exists() else None

    def test_mount_then_confirm_same_phone(self):
        self.assertEqual(self.run_fixture([row()], [row(ready=True)]), (0, PHONE))

    def test_skip_already_available(self):
        self.assertEqual(self.run_fixture([row(ready=True)], []), (0, None))

    def test_enforce_target_trust_and_usb(self):
        for devices in ([], [row("OTHER")], [row(), row()], [row(wired=False)], [row(trusted=False)]):
            with self.subTest(devices=devices):
                self.assertEqual(self.run_fixture(devices, []), (22, None))

    def test_requires_independent_availability(self):
        self.assertEqual(self.run_fixture([row()], [row(), row("OTHER", ready=True)]), (21, PHONE))


if __name__ == "__main__":
    unittest.main()
