#!/usr/bin/env bash
# Usage: check-macos-signature.sh <dmg> <app name> <bundle id> <certificate SHA-1>
# macOS keeps privacy permissions across updates only while the designated
# requirement stays the same. Checks that the app and `service` in the DMG have
# one that names the pinned certificate, not a cdhash, and that all nested code
# is signed with that certificate.

set -euo pipefail

dmg=$1
app_name=$2
bundle_id=$3
cert_sha1=$4

if ! [[ "$cert_sha1" =~ ^[0-9A-F]{40}$ ]]; then
  echo "::error::the certificate SHA-1 must be 40 uppercase hex digits" >&2
  exit 1
fi
cert_hash=$(tr 'A-F' 'a-f' <<<"$cert_sha1")

mount_point=$(mktemp -d)
cleanup() {
  hdiutil detach "$mount_point" -force >/dev/null 2>&1 || true
}
trap cleanup EXIT
hdiutil attach -readonly -nobrowse -mountpoint "$mount_point" "$dmg" >/dev/null
app_path="$mount_point/$app_name"

check_requirement() {
  local code=$1 identifier=$2 requirement
  # codesign prints "# " before a requirement that is implied, as for ad hoc.
  requirement=$(codesign -d -r- "$code" 2>/dev/null | sed -n -E 's/^(# )?designated => //p')
  echo "$(basename "$code"): designated => $requirement"
  # A self-signed certificate is both leaf and root. codesign names it as the
  # root when it has an Organization, and as the leaf when it does not.
  case "$requirement" in
    "identifier \"$identifier\" and certificate leaf = H\"$cert_hash\"") ;;
    "identifier \"$identifier\" and certificate root = H\"$cert_hash\"") ;;
    *)
      echo "::error::$code: the designated requirement does not name $identifier and the pinned certificate" >&2
      exit 1
      ;;
  esac
  codesign --verify --strict -R="=$requirement" "$code"
}

codesign --verify --deep --strict --verbose=2 "$app_path"
check_requirement "$app_path" "$bundle_id"
check_requirement "$app_path/Contents/MacOS/service" "$bundle_id.service"

count=0
while IFS= read -r -d '' code; do
  if [[ "$(file -b "$code")" == *Mach-O* ]]; then
    if ! codesign --verify --strict --all-architectures \
      -R="=certificate leaf = H\"$cert_hash\"" "$code"; then
      echo "::error::$code is not signed with the pinned certificate" >&2
      exit 1
    fi
    count=$((count + 1))
  fi
done < <(find "$app_path/Contents" -type f -print0)
if [[ "$count" -lt 3 ]]; then
  echo "::error::found only $count signed files in $app_name" >&2
  exit 1
fi
echo "All $count Mach-O files are signed with certificate $cert_sha1"
