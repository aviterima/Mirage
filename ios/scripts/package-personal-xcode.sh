#!/usr/bin/env bash
# Creates a clean, relocatable, personal-development Xcode project on the Mac builder.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
[[ "$(uname -s)" == Darwin ]] || { echo 'Use a macOS build runner.' >&2; exit 2; }
GEN="$ROOT/build/XcodeGen/.build/release/xcodegen"
LIB="$ROOT/DeviceBridge/build/aarch64-apple-ios/libmirage_device_bridge.a"
[[ -x "$GEN" && -s "$LIB" ]] || { echo 'Generate the project and build the iPhone bridge first.' >&2; exit 2; }
[[ "$(git -C "$ROOT/build/XcodeGen" rev-parse HEAD)" == 21ac9944b0ab546a07422dbed86f33dd2ebd76f8 ]]
SOURCE="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" diff --quiet HEAD -- ios || { echo 'Build a clean committed revision.' >&2; exit 2; }
OUT="$ROOT/build/PersonalXcode"
[[ ! -e "$OUT" ]] || { echo 'Use a fresh PersonalXcode output directory.' >&2; exit 2; }
mkdir -p "$OUT"
STAGE="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/mirage-xcode.XXXXXX")"
trap 'rm -rf -- "$STAGE"' EXIT
KIT="$STAGE/Mirage Personal Team"
mkdir -p "$KIT/DeviceBridge/build/aarch64-apple-ios" "$KIT/MacSetup/lib"
git -C "$REPO" archive HEAD:ios project.yml MirageApp MirageAppTests MirageUITests \
  MirageCore/Package.swift MirageCore/Sources MirageCore/Tests DeviceBridge/include DeviceBridge/THIRD-PARTY-NOTICES.txt \
  MacSetup/Personal.yml MacSetup/PreparePhone.swift MacSetup/include MacSetup/PERSONAL-TEAM.txt \
  scripts/prepare-developer-image.sh | tar -x -C "$KIT"
mv "$KIT/MacSetup/PERSONAL-TEAM.txt" "$KIT/START HERE.txt"
mv "$KIT/MacSetup/Personal.yml" "$KIT/Personal.yml"
python3 "$ROOT/MacSetup/vendor-kit-dependency.py" "$KIT" "$ROOT/MirageCore/Package.resolved"
cp "$LIB" "$KIT/DeviceBridge/build/aarch64-apple-ios/"
TARGET=aarch64-apple-darwin
export MACOSX_DEPLOYMENT_TARGET=13.0 CARGO_TARGET_DIR="$ROOT/build/MacSetupRust"
MANIFEST="$ROOT/MacSetup/usb/Cargo.toml"
rustup target add --toolchain 1.90.0 "$TARGET"
cargo +1.90.0 build --locked --manifest-path "$MANIFEST" --lib --release --target "$TARGET"
cp "$CARGO_TARGET_DIR/$TARGET/release/libmirage_usb_setup.a" "$KIT/MacSetup/lib/"
cargo +1.90.0 metadata --locked --manifest-path "$MANIFEST" --format-version 1 --filter-platform "$TARGET" |
  python3 "$ROOT/MacSetup/notices.py" > "$KIT/MacSetup/USB-Third-Party-Notices.txt"
"$GEN" generate --spec "$KIT/Personal.yml" --project "$KIT"
# Relocate before testing so Xcode's own builds prove that the generated paths travel.
mv "$KIT" "$STAGE/relocated project"
KIT="$STAGE/relocated project"
PROJECT="$KIT/Mirage.xcodeproj"
for scheme in Mirage 'Prepare This iPhone'; do test -f "$PROJECT/xcshareddata/xcschemes/$scheme.xcscheme"; done
xcodebuild -project "$PROJECT" -scheme Mirage -configuration Release -destination 'generic/platform=iOS' \
  -disableAutomaticPackageResolution -skipPackageUpdates -derivedDataPath "$STAGE/iPhoneBuild" CODE_SIGNING_ALLOWED=NO STRIP_INSTALLED_PRODUCT=NO COPY_PHASE_STRIP=NO build > "$STAGE/phone.log" 2>&1 || { tail -80 "$STAGE/phone.log"; exit 1; }
APP="$STAGE/iPhoneBuild/Build/Products/Release-iphoneos/Mirage.app"
VERSION="$(ruby -ryaml -e 'print YAML.load_file(ARGV[0]).dig("targets","Mirage","settings","base","MARKETING_VERSION")' "$KIT/project.yml")"
BUILD="$(ruby -ryaml -e 'print YAML.load_file(ARGV[0]).dig("targets","Mirage","settings","base","CURRENT_PROJECT_VERSION")' "$KIT/project.yml")"
python3 "$ROOT/scripts/verify-engineering-bundle.py" "$APP" iPhoneOS "$STAGE/phone-check.json" --version "$VERSION" --build "$BUILD"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :MirageNativeDeviceBridge' "$APP/Info.plist")" == enabled ]]
nm -g "$APP/Mirage" > "$STAGE/phone-symbols"
grep -Eq '[[:space:]]_mirage_device_connect_local_report$' "$STAGE/phone-symbols"
xcodebuild -project "$PROJECT" -scheme 'Prepare This iPhone' -configuration Debug -destination 'generic/platform=macOS' \
  -disableAutomaticPackageResolution -skipPackageUpdates -derivedDataPath "$STAGE/MacBuild" CODE_SIGNING_ALLOWED=NO build > "$STAGE/mac.log" 2>&1 || { tail -80 "$STAGE/mac.log"; exit 1; }
# Ship only source, prebuilt static libraries and the generated project/plists.
# Xcode may have created user-local workspace state while building; start clean for the recipient.
find "$PROJECT" -type d -name xcuserdata -prune -exec rm -rf '{}' +
[[ -z "$(find "$KIT" \( -name '*.mobileprovision' -o -name '*.p12' -o -name '*.ipa' -o -name '*.mobiledevicepairing' \) -print)" ]]
python3 - "$KIT" "$SOURCE" "$VERSION" "$BUILD" <<'PY'
import hashlib, json, pathlib, sys
kit = pathlib.Path(sys.argv[1]); files = {}
for path in sorted(kit.rglob('*')):
    if path.is_file():
        files[path.relative_to(kit).as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
manifest = {'source_commit':sys.argv[2], 'version':sys.argv[3], 'build':sys.argv[4],
            'requires_owner_signing':True, 'physical_install_verified':False, 'sha256':files}
(kit/'source-manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
PY
mv "$KIT" "$STAGE/Mirage Personal Team"
ZIP="$OUT/Mirage-iPhone-$VERSION-Personal-Team.zip"
ditto -c -k --norsrc --keepParent "$STAGE/Mirage Personal Team" "$ZIP"
unzip -tq "$ZIP"
(cd "$OUT" && shasum -a 256 "$(basename "$ZIP")" > SHA256SUMS.txt)
