#!/bin/bash
set -euo pipefail

# PhotoTriage for iPad
#
#   ./make-ipad.sh          generate the Xcode project and build for the iPad simulator
#   ./make-ipad.sh open     generate the project and open it in Xcode (run on a simulator or an iPad)
#   ./make-ipad.sh test     run the unit tests in an iPad simulator
#
# The Xcode project is generated from project.yml with XcodeGen and is not checked in.
# To run on your own iPad, put your team in iOS/Local.xcconfig (git-ignored):
#
#   DEVELOPMENT_TEAM = ABCDE12345

cd "$(dirname "$0")"

MODE="${1:-build}"
PROJECT="PhotoTriage.xcodeproj"
SCHEME="PhotoTriage-iPad"
DERIVED="build-ipad"

if ! command -v xcodegen &> /dev/null; then
    echo "Error: XcodeGen is not installed. Install it with: brew install xcodegen"
    exit 1
fi
if ! xcodebuild -version &> /dev/null; then
    echo "Error: full Xcode is required (xcodebuild not available)."
    exit 1
fi

echo "==> Generating $PROJECT"
xcodegen generate --quiet

# "UDID<tab>name" of the first installed iPad simulator, or nothing if no iOS simulator runtime is installed
first_ipad_simulator() {
    xcrun simctl list devices available 2>/dev/null \
        | sed -nE 's/^ *(iPad.*) \(([0-9A-F-]{36})\) \(.*$/\2	\1/p' | head -1
}
SIM="$(first_ipad_simulator)"
SIM_ID="${SIM%%$'\t'*}"
SIM_NAME="${SIM#*$'\t'}"

case "$MODE" in
    open)
        open "$PROJECT"
        ;;

    build)
        echo "==> Building for the iPad simulator"
        xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Debug \
            -destination 'generic/platform=iOS Simulator' \
            -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO -quiet build
        APP="$DERIVED/Build/Products/Debug-iphonesimulator/PhotoTriage.app"
        echo ""
        echo "Built $APP"
        if [[ -n "$SIM" ]]; then
            echo "Run it in a simulator ($SIM_NAME):"
            echo "  xcrun simctl boot $SIM_ID; open -a Simulator"
            echo "  xcrun simctl install booted \"$APP\" && xcrun simctl launch booted com.phototype.phototriage"
        else
            echo "No iPad simulator is installed (Xcode > Settings > Components, or: xcodebuild -downloadPlatform iOS)."
        fi
        echo "Or run './make-ipad.sh open' and press Run in Xcode to use a simulator or your iPad."
        ;;

    test)
        if [[ -z "$SIM" ]]; then
            echo "Error: no iPad simulator is installed."
            echo "Install an iOS simulator runtime (Xcode > Settings > Components, or: xcodebuild -downloadPlatform iOS)."
            exit 1
        fi
        echo "==> Testing on $SIM_NAME"
        xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Debug \
            -destination "platform=iOS Simulator,id=$SIM_ID" \
            -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO -quiet test
        ;;

    *)
        echo "Usage: $0 [build|open|test]"
        exit 1
        ;;
esac
