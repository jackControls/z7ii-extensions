#!/bin/bash
# Runs on a fresh Mac. No upstream scripts or executables run on this host.
set -euo pipefail
umask 077

# A failed standalone [[ ... ]] can continue under macOS Bash 3.2 with set -e.
fail() {
  echo "::error::$1" >&2
  exit 1
}

check_bundle() {
  local app=$1 arch=$2 plist="$1/Contents/Info.plist" bin="$1/Contents/MacOS/Z7IITools" special
  # The shared desktop bundle contains one program and no links, helpers or plug-ins.
  special=$(find "$app" ! -type f ! -type d -print -quit)
  [[ -z "$special" ]] || fail "Unexpected link or special file in $arch app"
  (cd "$app" && find . -type f -print | LC_ALL=C sort) | diff -u - <(cat <<'FILES'
./Contents/Info.plist
./Contents/MacOS/Z7IITools
./Contents/Resources/AppIcon.icns
./Contents/Resources/LICENSE
./Contents/Resources/menu-font-license.txt
./Contents/Resources/rawler-LICENSE.txt
./Contents/_CodeSignature/CodeResources
FILES
  )
  [[ "$(plutil -extract CFBundleExecutable raw "$plist")" == Z7IITools ]] || fail "Wrong $arch executable"
  [[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == local.z7ii.extensions.tools ]] || fail "Wrong $arch bundle ID"
  [[ -z "$TAG" || "$(plutil -extract Z7IIModuleVersion raw "$plist")" == "$TAG" ]] || fail "Wrong $arch version for $TAG"
  [[ "$(lipo -archs "$bin")" == "$arch" ]] || fail "Expected $arch architecture"
  # The Actions artifact transfer retains file contents but drops the execute bit.
  chmod 755 "$bin"
  codesign --verify --strict --deep "$app"
}

prepare_identity() {
  : "${APPLE_CERTIFICATE:?}" "${APPLE_CERTIFICATE_PASSWORD:?}" "${APPLE_API_PRIVATE_KEY:?}"
  : "${APPLE_API_KEY:?}" "${APPLE_API_ISSUER:?}"
  credentials=$(mktemp -d "$RUNNER_TEMP/mac-signing.XXXXXX")
  keychain="$credentials/signing.keychain-db"
  trap 'security delete-keychain "$keychain" 2>/dev/null || true; rm -rf "$credentials"' EXIT
  local password
  password=$(openssl rand -hex 32)
  printf '%s' "$APPLE_API_PRIVATE_KEY" > "$credentials/notary.p8"
  printf '%s' "$APPLE_CERTIFICATE" | base64 -D > "$credentials/id.p12"
  unset APPLE_API_PRIVATE_KEY APPLE_CERTIFICATE
  security create-keychain -p "$password" "$keychain"
  security set-keychain-settings -lut 3600 "$keychain"
  security unlock-keychain -p "$password" "$keychain"
  security import "$credentials/id.p12" -k "$keychain" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
  unset APPLE_CERTIFICATE_PASSWORD
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
  security list-keychains -d user -s "$keychain"
  identity=$(security find-identity -v -p codesigning "$keychain" | awk '/"Developer ID Application:/ {print $2}')
  [[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]] || fail 'Expected exactly one Developer ID Application identity'
}

notarize() {
  local app=$1 zip="$credentials/submit-$2.zip" result="$credentials/result-$2.json"
  codesign --force --options runtime --timestamp --keychain "$keychain" --sign "$identity" "$app"
  codesign --verify --deep --strict "$app"
  ditto -c -k --keepParent "$app" "$zip"
  xcrun notarytool submit "$zip" --key "$credentials/notary.p8" --key-id "$APPLE_API_KEY" \
    --issuer "$APPLE_API_ISSUER" --wait --timeout 20m --output-format json > "$result"
  jq '{id, status}' "$result"
  jq -e '.status == "Accepted"' "$result" >/dev/null
  xcrun stapler staple "$app"
}

mode=${1:?Expected check or sign}
case "$mode" in
  check) output=rehearsal ;;
  sign)
    [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Signing requires a stable release tag'
    output=signed
    ;;
  *) exit 2 ;;
esac
# Validate both architectures before creating a keychain or signing either app.
for arch in arm64 x86_64; do
  app="stage/$arch/Z7II Tools.app"
  if [[ "$mode" == check ]]; then
    mkdir -p "stage/$arch"
    mv "incoming/app-$arch" "$app"
  fi
  check_bundle "$app" "$arch"
done
if [[ "$mode" == sign ]]; then
  prepare_identity
fi

mkdir "$output"
for arch in arm64 x86_64; do
  label=${arch/x86_64/x64}
  app="stage/$arch/Z7II Tools.app"
  if [[ "$mode" == check ]]; then
    zip="$output/REHEARSAL-macos-$label.zip"
  else
    notarize "$app" "$arch"
    zip="$output/Z7II-Tools-$TAG-macos-$label.zip"
  fi
  # The ticket is attached to the app. Repackage and check the final download.
  ditto -c -k --keepParent "$app" "$zip"
  unpack="$RUNNER_TEMP/unpacked-$mode-$arch"
  ditto -x -k "$zip" "$unpack"
  codesign --verify --strict --deep "$unpack/Z7II Tools.app"
  if [[ "$mode" == sign ]]; then
    xcrun stapler validate "$unpack/Z7II Tools.app"
    spctl --assess --type execute --verbose "$unpack/Z7II Tools.app"
  fi
done
(cd "$output" && shasum -a 256 ./*.zip > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
