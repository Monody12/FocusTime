#!/usr/bin/env bash
set -euo pipefail

# Inside-out code signing helper for FocusMyTime.app (macOS Intel x64).
# Uses the persistent self-signed certificate from CI Secrets when provided
# (keeps Designated Requirement stable across updates to reduce TCC resets),
# and falls back to clean inside-out ad-hoc signing without get-task-allow.

app_path="${1:-build/macos/Build/Products/Release/FocusMyTime.app}"
entitlements_path="${2:-macos/Runner/Release.entitlements}"

if [[ ! -d "$app_path" ]]; then
  echo "macOS .app bundle not found: $app_path" >&2
  exit 1
fi

if [[ ! -f "$entitlements_path" ]]; then
  echo "Entitlements file not found: $entitlements_path" >&2
  exit 1
fi

sign_identity="-"
temp_keychain=""
temp_p12=""

cleanup() {
  if [[ -n "$temp_keychain" ]]; then
    security delete-keychain "$temp_keychain" >/dev/null 2>&1 || true
  fi
  if [[ -n "$temp_p12" ]]; then
    rm -f "$temp_p12"
  fi
}
trap cleanup EXIT

if [[ -n "${MACOS_CERT_P12_BASE64:-}" && -n "${MACOS_CERT_PASSWORD:-}" ]]; then
  temp_p12="$(mktemp -t focusmytime-cert).p12"
  temp_keychain="$(mktemp -t focusmytime-kc).keychain-db"
  keychain_password="$(openssl rand -hex 24)"

  printf '%s' "$MACOS_CERT_P12_BASE64" | tr -d '[:space:]' | base64 --decode > "$temp_p12"

  security create-keychain -p "$keychain_password" "$temp_keychain"
  security set-keychain-settings -lut 21600 "$temp_keychain"
  security unlock-keychain -p "$keychain_password" "$temp_keychain"
  security import "$temp_p12" \
    -k "$temp_keychain" \
    -P "$MACOS_CERT_PASSWORD" \
    -T /usr/bin/codesign \
    -T /usr/bin/security \
    >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$temp_keychain" >/dev/null

  # Prepend our temporary keychain to the search list without dropping system keychains.
  existing_keychains="$(security list-keychains -d user | tr -d '"' | awk '{$1=$1};1')"
  # shellcheck disable=SC2086
  security list-keychains -d user -s "$temp_keychain" $existing_keychains

  if [[ -n "${MACOS_CERT_IDENTITY:-}" ]]; then
    sign_identity="$MACOS_CERT_IDENTITY"
  else
    detected_identity="$(security find-identity -v -p codesigning "$temp_keychain" | sed -n 's/.*"\(.*\)".*/\1/p' | head -n 1)"
    if [[ -z "$detected_identity" ]]; then
      detected_identity="$(security find-identity -p codesigning "$temp_keychain" | sed -n 's/.*"\(.*\)".*/\1/p' | head -n 1)"
    fi
    if [[ -z "$detected_identity" ]]; then
      echo "No code signing identity found inside MACOS_CERT_P12_BASE64." >&2
      exit 1
    fi
    sign_identity="$detected_identity"
  fi
  echo "Using persistent macOS signing identity: $sign_identity"
else
  echo "::warning::MACOS_CERT_P12_BASE64 / MACOS_CERT_PASSWORD not set; falling back to ad-hoc signing."
fi

sign_item() {
  local target="$1"
  codesign --force --sign "$sign_identity" --timestamp=none "$target"
}

# 1. Sign nested Sparkle helpers and inner executables first (inside-out).
sparkle_framework="$app_path/Contents/Frameworks/Sparkle.framework"
if [[ -d "$sparkle_framework" ]]; then
  sparkle_ver="$sparkle_framework/Versions/B"
  if [[ ! -d "$sparkle_ver" ]]; then
    sparkle_ver="$sparkle_framework/Versions/Current"
  fi
  if [[ -d "$sparkle_ver/XPCServices" ]]; then
    while IFS= read -r -d '' xpc_bundle; do
      sign_item "$xpc_bundle"
    done < <(find "$sparkle_ver/XPCServices" -maxdepth 1 -name '*.xpc' -print0)
  fi
  if [[ -f "$sparkle_ver/Autoupdate" ]]; then
    sign_item "$sparkle_ver/Autoupdate"
  fi
  if [[ -d "$sparkle_ver/Updater.app" ]]; then
    sign_item "$sparkle_ver/Updater.app"
  fi
  sign_item "$sparkle_framework"
fi

# 2. Sign remaining frameworks and dylibs inside Contents/Frameworks.
frameworks_dir="$app_path/Contents/Frameworks"
if [[ -d "$frameworks_dir" ]]; then
  while IFS= read -r -d '' dylib; do
    sign_item "$dylib"
  done < <(find "$frameworks_dir" -type f -name '*.dylib' -print0)

  while IFS= read -r -d '' fw; do
    if [[ "$fw" == "$sparkle_framework" ]]; then
      continue
    fi
    sign_item "$fw"
  done < <(find "$frameworks_dir" -maxdepth 1 -name '*.framework' -print0)
fi

# 3. Sign the outer app bundle with Release entitlements (no get-task-allow).
codesign --force \
  --sign "$sign_identity" \
  --entitlements "$entitlements_path" \
  --timestamp=none \
  "$app_path"

codesign --verify --deep --strict --verbose=2 "$app_path"

entitlements_dump="$(codesign -d --entitlements - "$app_path" 2>&1 || true)"
if echo "$entitlements_dump" | grep -q "com.apple.security.get-task-allow"; then
  echo "Release bundle unexpectedly contains com.apple.security.get-task-allow!" >&2
  echo "$entitlements_dump" >&2
  exit 1
fi

echo "Signed and verified $app_path"
codesign -dv --verbose=2 "$app_path" 2>&1 || true
