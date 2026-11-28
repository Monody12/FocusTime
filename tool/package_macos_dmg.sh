#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

app_path="${1:-build/macos/Build/Products/Release/FocusMyTime.app}"
output_dmg="${2:-}"

if [[ -z "$output_dmg" ]]; then
  app_version="$(sed -n 's/^version: \([^+]*\).*/\1/p' pubspec.yaml)"
  output_dmg="FocusMyTime-macOS-x64-v${app_version}.dmg"
fi

if [[ ! -d "$app_path" ]]; then
  echo "macOS .app bundle not found: $app_path" >&2
  exit 1
fi

executable_path="$app_path/Contents/MacOS/FocusMyTime"
if [[ ! -f "$executable_path" ]]; then
  echo "macOS executable not found: $executable_path" >&2
  exit 1
fi

archs="$(lipo -archs "$executable_path")"
echo "Detected architectures for $executable_path: $archs"
if [[ " $archs " != *" x86_64 "* ]]; then
  echo "Expected x86_64 architecture in $executable_path, got: $archs" >&2
  exit 1
fi

staging_dir="$(mktemp -d)"
trap 'rm -rf "$staging_dir"' EXIT

cp -R "$app_path" "$staging_dir/FocusMyTime.app"
ln -s /Applications "$staging_dir/Applications"

rm -f "$output_dmg"
hdiutil create \
  -volname "FocusMyTime" \
  -srcfolder "$staging_dir" \
  -ov \
  -format UDZO \
  "$output_dmg"

echo "Created $output_dmg"
ls -lh "$output_dmg"
