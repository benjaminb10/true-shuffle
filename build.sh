#!/bin/zsh
# Builds True Shuffle in Release and installs it in /Applications.
# Usage: ./build.sh [--open]   (--open relaunches the app afterwards)
set -e
cd "$(dirname "$0")"
command -v xcodegen >/dev/null || { echo "xcodegen is required: brew install xcodegen"; exit 1; }
[[ -f Config/Local.xcconfig ]] || { echo "Missing Config/Local.xcconfig: copy Config/Local.example.xcconfig and add your Spotify Client ID."; exit 1; }
xcodegen generate >/dev/null
xcodebuild -project TrueShuffle.xcodeproj -scheme TrueShuffle -configuration Release -derivedDataPath build/dd build 2>&1 | grep -E "error:|BUILD"
osascript -e 'tell application "True Shuffle" to quit' 2>/dev/null || true
sleep 1
ditto "build/dd/Build/Products/Release/True Shuffle.app" "/Applications/True Shuffle.app"
[[ "$1" == "--open" ]] && open "/Applications/True Shuffle.app"
echo "Installed: /Applications/True Shuffle.app"
