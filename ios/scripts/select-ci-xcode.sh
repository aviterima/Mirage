#!/bin/bash
set -euo pipefail
for app in /Applications/Xcode_26.3.app /Applications/Xcode_26.3.0.app; do
  if [[ -x "$app/Contents/Developer/usr/bin/xcodebuild" ]]; then
    echo "DEVELOPER_DIR=$app/Contents/Developer" >> "$GITHUB_ENV"
    echo "Using $app for the recipient Mac configuration."
    exit 0
  fi
done
echo "Xcode 26.3 is unavailable on this runner. Testing with its installed default."
xcodebuild -version
