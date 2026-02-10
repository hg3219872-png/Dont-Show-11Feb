#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# Use a timestamp build number so every build is uniquely identifiable.
BUILD_NUMBER="$(date +%Y%m%d%H%M)"

# Keep marketing version stable unless overridden.
MARKETING_VERSION="${MARKETING_VERSION:-0.1.1}"

# Update project.yml so xcodegen writes the correct Info.plist values.
perl -pi -e 's/^(\s*CURRENT_PROJECT_VERSION:\s*).*/${1}'"${BUILD_NUMBER}"'/' project.yml
perl -pi -e 's/^(\s*MARKETING_VERSION:\s*).*/${1}'"${MARKETING_VERSION}"'/' project.yml
perl -pi -e 's/^(\s*CFBundleVersion:\s*\").*(\")/${1}'"${BUILD_NUMBER}"'${2}/' project.yml
perl -pi -e 's/^(\s*CFBundleShortVersionString:\s*\").*(\")/${1}'"${MARKETING_VERSION}"'${2}/' project.yml

# Also keep the checked-in Info.plist in sync (xcodegen will overwrite it anyway).
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER}" \
  -c "Set :CFBundleShortVersionString ${MARKETING_VERSION}" \
  "Sources/ScreenRedactorPro/Info.plist"

echo "Build version set to ${MARKETING_VERSION} (${BUILD_NUMBER})"
