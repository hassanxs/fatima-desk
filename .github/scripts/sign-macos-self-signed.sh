#!/usr/bin/env bash
# Usage: sign-macos-self-signed.sh <app> <certificate SHA-1>
# Signs the app with the certificate in MACOS_SIGN_P12_BASE64 and
# MACOS_SIGN_P12_PASSWORD. Never falls back to ad hoc signing.

set -euo pipefail

app_path=$1
cert_sha1=$2

: "${MACOS_SIGN_P12_BASE64:?secret MACOS_SIGN_P12_BASE64 is not set}"
: "${MACOS_SIGN_P12_PASSWORD:?secret MACOS_SIGN_P12_PASSWORD is not set}"
if ! [[ "$cert_sha1" =~ ^[0-9A-F]{40}$ ]]; then
  echo "::error::the certificate SHA-1 must be 40 uppercase hex digits" >&2
  exit 1
fi

umask 077
work_dir=$(mktemp -d)
keychain="$work_dir/signing.keychain-db"
cleanup() {
  security delete-keychain "$keychain" >/dev/null 2>&1 || true
  rm -rf "$work_dir"
}
trap cleanup EXIT

keychain_password=$(openssl rand -hex 24)
printf '%s' "$MACOS_SIGN_P12_BASE64" | base64 --decode > "$work_dir/cert.p12"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$work_dir/cert.p12" -f pkcs12 -k "$keychain" \
  -P "$MACOS_SIGN_P12_PASSWORD" -T /usr/bin/codesign >/dev/null
rm -f "$work_dir/cert.p12"
security set-key-partition-list -S apple-tool:,apple: -s \
  -k "$keychain_password" "$keychain" >/dev/null

# codesign only finds the private key in a keychain on the search list.
keychains=("$keychain")
while IFS= read -r existing; do
  keychains+=("$existing")
done < <(security list-keychains -d user | sed -e 's/^[[:space:]]*"//' -e 's/"$//')
security list-keychains -d user -s "${keychains[@]}"

# No -v: it hides self-signed certificates, which are not trusted here.
identities=$(security find-identity -p codesigning "$keychain")
if [[ "$identities" != *"$cert_sha1"* ]]; then
  echo "::error::the signing certificate does not match the pinned SHA-1 $cert_sha1" >&2
  exit 1
fi

# No hardened runtime: its library validation needs a Team ID, which a
# self-signed certificate does not have, so the app could not load its
# own frameworks.
sign_args=(--force --timestamp=none --keychain "$keychain" --sign "$cert_sha1")

main_executable="$app_path/Contents/MacOS/$(plutil -extract CFBundleExecutable raw "$app_path/Contents/Info.plist")"
bundle_id=$(plutil -extract CFBundleIdentifier raw "$app_path/Contents/Info.plist")
service_path="$app_path/Contents/MacOS/service"

while IFS= read -r -d '' code; do
  if [[ "$code" == "$main_executable" || "$code" == "$service_path" ]]; then
    continue
  fi
  if [[ "$(file -b "$code")" == *Mach-O* ]]; then
    codesign "${sign_args[@]}" "$code"
  fi
done < <(find "$app_path/Contents" -type f -print0)

while IFS= read -r -d '' bundle; do
  codesign "${sign_args[@]}" "$bundle"
done < <(find "$app_path/Contents" -depth -type d \
  \( -name '*.framework' -o -name '*.xpc' -o -name '*.appex' -o -name '*.app' \) -print0)

codesign "${sign_args[@]}" --identifier "$bundle_id.service" "$service_path"
codesign "${sign_args[@]}" "$app_path"
