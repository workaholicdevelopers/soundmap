#!/bin/bash
# Build a local, ad-hoc signed copy or run the standalone XCTest bundle.
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-}" in
    build) action=build; configuration=Release ;;
    test)  action=test;  configuration=Debug ;;
    *) echo "Usage: scripts/xcode.sh build|test" >&2; exit 64 ;;
esac
shift
for argument in "$@"; do
    case "$argument" in
        -only-testing:SoundmapTests/*|-skip-testing:SoundmapTests/*) ;;
        *) echo "Only XCTest selectors are supported." >&2; exit 64 ;;
    esac
done
command -v xcodegen >/dev/null || { echo "Install XcodeGen and try again." >&2; exit 1; }
command -v xcodebuild >/dev/null || { echo "Select a full Xcode installation." >&2; exit 1; }
# Keep hardware probes, migration tests and screenshot generation opt-in in Xcode.
unset SOUNDMAP_PROBE TEST_RUNNER_SOUNDMAP_PROBE SOUNDMAP_REAL_SETTINGS TEST_RUNNER_SOUNDMAP_REAL_SETTINGS \
      SOUNDMAP_SCREENSHOTS TEST_RUNNER_SOUNDMAP_SCREENSHOTS
xcodegen generate --quiet
if [[ "$action" = test ]]; then
    # A hosted test bundle could start the app and touch the audio devices.
    settings=$(xcodebuild -project Soundmap.xcodeproj -target SoundmapTests -configuration Debug -showBuildSettings)
    if grep -Eq '^[[:space:]]*(TEST_HOST|BUNDLE_LOADER|TEST_TARGET_NAME)[[:space:]]*=[[:space:]]*[^[:space:]]' <<<"$settings"; then
        echo "Tests must run without a host application." >&2
        exit 1
    fi
fi
xcodebuild -project Soundmap.xcodeproj -scheme Soundmap \
    -destination "platform=macOS,arch=$(uname -m)" \
    -configuration "$configuration" -derivedDataPath "$PWD/build/DerivedData" \
    -parallel-testing-enabled NO -jobs 4 \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
    "$action" "$@"
if [[ "$action" = build ]]; then
    echo "Local build at build/DerivedData/Build/Products/Release/Soundmap.app"
fi
