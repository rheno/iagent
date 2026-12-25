#!/bin/zsh
# Puts Anthropic's `ant` CLI next to iagent as `iagent-ant`; `iagent --login anthropic` runs it.
#   scripts/fetch-ant.sh            # for the debug build → .build/debug
#   scripts/fetch-ant.sh dist       # what build-release.sh does
# To update: change the version and both checksums (ant_<version>_checksums.txt in the GitHub release).
set -euo pipefail
cd "${0:A:h}/.."

version=2.24.0
case "$(uname -m)" in
  arm64)  arch=arm64; sum=9785e3d9d694f4ad8761b438eaef9340d7f7a9aeaed62093cd120599ba0e36fe ;;
  x86_64) arch=amd64; sum=3b6d8c3cbf58feeccefea015a6b1c574928ba067897b84d83ced1678dd9917f3 ;;
  *) echo "error: no ant build for $(uname -m)" >&2; exit 1 ;;
esac
# Must match AnthropicLogin.requirement.
requirement='anchor apple generic and certificate leaf[subject.OU] = "Q6L2SF6YDW" and identifier "ant"'

dest="${1:-.build/debug}"
mkdir -p "$dest"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

curl --proto '=https' --proto-redir '=https' -fsSL -o "$tmp/ant.zip" \
  "https://github.com/anthropics/anthropic-cli/releases/download/v$version/ant_${version}_macos_$arch.zip"
echo "$sum  $tmp/ant.zip" | shasum -a 256 --check --quiet -
unzip -q "$tmp/ant.zip" ant LICENSE LICENSE-MIT -d "$tmp"
codesign --verify --strict -R="$requirement" "$tmp/ant"

install -m 755 "$tmp/ant" "$dest/iagent-ant"
# Apache 2.0 section 4 requires the license to travel with the binary.
cat "$tmp/LICENSE" "$tmp/LICENSE-MIT" > "$dest/iagent-ant.LICENSE"
echo "ant $version → $dest/iagent-ant"
