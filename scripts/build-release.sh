#!/bin/zsh
# Builds a release binary signed with the hardened runtime.
#   scripts/build-release.sh                          # ad-hoc signature (local use)
#   SIGN_IDENTITY="Developer ID Application: …" scripts/build-release.sh   # distributable; then notarize:
#   xcrun notarytool submit dist/iagent.zip --keychain-profile <profile> --wait
set -euo pipefail
cd "${0:A:h}/.."

swift build -c release
mkdir -p dist
cp .build/release/iagent dist/iagent
scripts/fetch-ant.sh dist   # keeps Anthropic's own signature, which iagent checks before running it

identity="${SIGN_IDENTITY:--}"
codesign --force --options runtime --timestamp=none \
  --identifier dev.iagent.cli \
  --entitlements iAgent.entitlements \
  --sign "$identity" dist/iagent
if [[ "$identity" != "-" ]]; then
  codesign --force --options runtime --timestamp --identifier dev.iagent.cli \
    --entitlements iAgent.entitlements --sign "$identity" dist/iagent
  rm -rf dist/pkg dist/iagent.zip && mkdir dist/pkg
  cp dist/iagent dist/iagent-ant dist/iagent-ant.LICENSE LICENSE NOTICE dist/pkg/
  ditto -c -k dist/pkg dist/iagent.zip
  rm -rf dist/pkg
fi

codesign --verify --strict --verbose=2 dist/iagent
codesign -d --entitlements - --verbose=2 dist/iagent 2>&1 | grep -E "flags|Identifier|automation|personal"
shasum -a 256 dist/iagent
