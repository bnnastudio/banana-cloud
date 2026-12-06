#!/bin/bash
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p "$TASK_ROOT/build"
if [[ -z "${TEAM_ID:-}" ]]; then
    xcodebuild -project "$TASK_ROOT/ios/CloudPhotos.xcodeproj" \
      -scheme CloudPhotos -configuration Release -destination 'generic/platform=iOS' \
      -derivedDataPath "$TASK_ROOT/build/DerivedData" \
      CODE_SIGNING_ALLOWED=NO build
    printf '\nUnsigned app: %s\n' "$TASK_ROOT/build/DerivedData/Build/Products/Release-iphoneos/CloudPhotos.app"
    python3 "$TASK_ROOT/scripts/package-ios.py"
    printf 'Open the Xcode project to sign and install on your iPhone. No tests were run.\n'
else
    signing_args=("DEVELOPMENT_TEAM=$TEAM_ID")
    if [[ -n "${BUNDLE_ID:-}" ]]; then
        signing_args+=("PRODUCT_BUNDLE_IDENTIFIER=$BUNDLE_ID")
    fi
    xcodebuild -project "$TASK_ROOT/ios/CloudPhotos.xcodeproj" \
      -scheme CloudPhotos -configuration Release -destination 'generic/platform=iOS' \
      -archivePath "$TASK_ROOT/build/CloudPhotos.xcarchive" \
      -derivedDataPath "$TASK_ROOT/build/DerivedData" \
      -allowProvisioningUpdates "${signing_args[@]}" archive
    printf '\nArchive: %s\n' "$TASK_ROOT/build/CloudPhotos.xcarchive"
    printf 'Export from Xcode Organizer using Debugging or Release Testing for your registered devices.\n'
fi
