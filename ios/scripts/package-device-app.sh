#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
BRIDGE="$ROOT/DeviceBridge/build/aarch64-apple-ios/libmirage_device_bridge.a"
[[ "$(uname -s)" == Darwin && $# == 0 ]] || { echo 'Run package-device-app.sh on macOS.' >&2; exit 1; }
git -C "$REPO" diff --quiet HEAD -- ios || { echo 'Package requires clean checked-out iOS sources.' >&2; exit 1; }
[[ -z "$(git -C "$REPO" ls-files --others --exclude-standard -- ios)" ]] || { echo 'Untracked iOS input found.' >&2; exit 1; }
SOURCE="$(git -C "$REPO" rev-parse HEAD)"
BRIDGE_SHA="$(shasum -a 256 "$BRIDGE" | awk '{print $1}')"
VERSION="$(ruby -ryaml -e 'print YAML.load_file(ARGV[0]).fetch("targets").fetch("Mirage").fetch("settings").fetch("base").fetch("MARKETING_VERSION")' "$ROOT/project.yml")"
BUILD="$(ruby -ryaml -e 'print YAML.load_file(ARGV[0]).fetch("targets").fetch("Mirage").fetch("settings").fetch("base").fetch("CURRENT_PROJECT_VERSION")' "$ROOT/project.yml")"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ && "$BUILD" =~ ^[0-9]+$ ]] || exit 1

APP="$ROOT/build/DeviceDerivedData/Build/Products/Debug-iphoneos/Mirage.app"
PLIST="$APP/Info.plist"
EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST")"
[[ -n "$EXECUTABLE" && "$EXECUTABLE" != */* && "$EXECUTABLE" != . && "$EXECUTABLE" != .. ]]
[[ -x "$APP/$EXECUTABLE" ]]
[[ "$(xcrun lipo -archs "$APP/$EXECUTABLE")" == arm64 ]]
xcrun vtool -show-build "$APP/$EXECUTABLE" | grep -Eq 'platform[[:space:]]+IOS[[:space:]]*$'
[[ ! -e "$APP/embedded.mobileprovision" && ! -d "$APP/_CodeSignature" ]]
if codesign --display "$APP" >/dev/null 2>&1; then
  echo 'Expected an unsigned app; refusing to label a signed bundle unsigned.' >&2
  exit 1
fi

OUT="$ROOT/build/Package"
mkdir -p "$OUT"
python3 "$ROOT/scripts/verify-engineering-bundle.py" "$APP" iPhoneOS "$OUT/bundle-validation.json" --version "$VERSION" --build "$BUILD"
IPA="$OUT/Mirage-iPhone-$VERSION-unsigned.ipa"
[[ ! -e "$IPA" ]] || { echo 'Package already exists; use a fresh build directory.' >&2; exit 1; }
STAGE="$(mktemp -d "$ROOT/build/ipa-stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/Payload"
# Copy the entire Debug bundle, including debug/preview dylibs and executable modes.
ditto "$APP" "$STAGE/Payload/Mirage.app"
ditto -c -k --norsrc --keepParent "$STAGE/Payload" "$IPA"
unzip -tq "$IPA"

python3 - "$REPO" "$APP" "$IPA" "$SOURCE" "$BRIDGE_SHA" <<'PY'
import datetime
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import stat
import subprocess
import sys
import zipfile

repo, app, ipa = map(Path, sys.argv[1:4])
source, bridge_sha = sys.argv[4:6]
def sha(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()
def command(*args):
    return subprocess.check_output(args, cwd=repo, text=True).strip()

with (app / 'Info.plist').open('rb') as stream:
    info = plistlib.load(stream)
expected_info = {
    'CFBundlePackageType': 'APPL',
    'CFBundleIdentifier': 'com.mirage.iphone',
    'CFBundleSupportedPlatforms': ['iPhoneOS'],
    'DTPlatformName': 'iphoneos',
}
for key, expected in expected_info.items():
    assert info.get(key) == expected, f'{key}: expected {expected!r}, got {info.get(key)!r}'
device_families = info.get('UIDeviceFamily')
assert device_families == [1], 'Mirage must target iPhone only.'
print(f'Validated iPhone bundle metadata; UIDeviceFamily={device_families!r}')
prefix = 'Payload/Mirage.app/'
bundle_files = {}
with zipfile.ZipFile(ipa) as archive:
    assert archive.testzip() is None
    for entry in archive.infolist():
        path = PurePosixPath(entry.filename)
        assert not path.is_absolute() and '..' not in path.parts
        assert entry.filename == 'Payload/' or entry.filename.startswith(prefix)
    for path in sorted(app.rglob('*')):
        if path.is_file():
            relative = path.relative_to(app).as_posix()
            entry = archive.getinfo(prefix + relative)
            digest = hashlib.sha256(archive.read(entry)).hexdigest()
            assert digest == sha(path), relative
            if path.stat().st_mode & stat.S_IXUSR:
                assert (entry.external_attr >> 16) & stat.S_IXUSR, relative
            bundle_files[relative] = digest
    executable = archive.getinfo(prefix + info['CFBundleExecutable'])
    assert (executable.external_attr >> 16) & stat.S_IXUSR

source_paths = [
    'ios/MirageApp', 'ios/MirageCore', 'ios/DeviceBridge/src',
    'ios/DeviceBridge/include', 'ios/DeviceBridge/Cargo.toml',
    'ios/DeviceBridge/Cargo.lock', 'ios/DeviceBridge/THIRD-PARTY-NOTICES.txt',
    'ios/project.yml', 'ios/scripts/build-device-app.sh', 'ios/scripts/generate-project.sh',
]
manifest = {
    'created_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
    'package': ipa.name,
    'package_sha256': sha(ipa),
    'source_commit': command('git', 'rev-parse', 'HEAD'),
    'source_objects': {p: command('git', 'rev-parse', 'HEAD:' + p) for p in source_paths},
    'native_library': {
        'sha256': bridge_sha,
        'source_commit': source,
        'package_workflow_run': os.environ.get('GITHUB_RUN_ID'),
    },
    'package_workflow_run': os.environ.get('GITHUB_RUN_ID'),
    'repository': os.environ.get('GITHUB_REPOSITORY'),
    'xcode': command('xcodebuild', '-version'),
    'swift': command('swift', '--version'),
    'bundle_identifier': info['CFBundleIdentifier'],
    'version': info['CFBundleShortVersionString'],
    'build': info['CFBundleVersion'],
    'platform': 'iphoneos',
    'device_families': device_families,
    'architecture': 'arm64',
    'configuration': 'Debug with MIRAGE_DEVICE_BRIDGE',
    'signing': 'unsigned; must be signed and provisioned before installation',
    'hardware_installation_verified': False,
    'device_output_verified': False,
    'bundle_file_sha256': bundle_files,
}
manifest_path = ipa.parent / 'source-manifest.json'
manifest_path.write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
(ipa.parent / 'SHA256SUMS.txt').write_text(
    ''.join(f'{sha(path)}  {path.name}\n' for path in [ipa, manifest_path]), encoding='utf-8'
)
print(f'Unsigned engineering IPA: {ipa}')
print(f'SHA256: {sha(ipa)}')
PY
