#!/usr/bin/env bash
# Signs the darwin binaries with an Apple Developer ID and has Apple notarise
# them.
#
#   release/sign-macos.sh BINARY...        (macOS only)
#
# NEVER RUN: this repository has no Developer ID, so nothing here has been
# exercised. The release workflow runs it only when the secrets below exist,
# and a failure here stops the release before anything is attached to it.
#
#   APPLE_DEVELOPER_ID_P12            base64 of the "Developer ID Application"
#                                     certificate and its key, as a .p12
#   APPLE_DEVELOPER_ID_P12_PASSWORD   the .p12's password
#   APPLE_NOTARY_KEY_P8               base64 of an App Store Connect API key (.p8)
#   APPLE_NOTARY_KEY_ID               that key's ID
#   APPLE_NOTARY_ISSUER_ID            the issuer ID of the team that owns it
#
# A bare binary cannot carry a stapled ticket, so Gatekeeper looks the
# notarisation up online the first time the binary runs.
set -euo pipefail

: "${APPLE_DEVELOPER_ID_P12:?}" "${APPLE_DEVELOPER_ID_P12_PASSWORD:?}"
: "${APPLE_NOTARY_KEY_P8:?}" "${APPLE_NOTARY_KEY_ID:?}" "${APPLE_NOTARY_ISSUER_ID:?}"
if [ "$#" -eq 0 ]; then
  echo "usage: sign-macos.sh BINARY..." >&2
  exit 2
fi

work=$(mktemp -d)
keychain=$work/signing.keychain-db
cleanup() {
  security delete-keychain "$keychain" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

# A keychain of its own, so the certificate never touches the login keychain.
keychain_password=$(openssl rand -hex 24)
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
printf '%s' "$APPLE_DEVELOPER_ID_P12" | base64 --decode >"$work/certificate.p12"
security import "$work/certificate.p12" -k "$keychain" -P "$APPLE_DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_password" "$keychain" >/dev/null
# shellcheck disable=SC2046
security list-keychains -d user -s "$keychain" $(security list-keychains -d user | tr -d '"')

identity=$(security find-identity -v -p codesigning "$keychain" |
  sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1)
if [ -z "$identity" ]; then
  echo "sign-macos: the .p12 holds no Developer ID Application identity" >&2
  exit 1
fi

for binary in "$@"; do
  codesign --force --timestamp --options runtime --identifier io.6net.cli \
    --keychain "$keychain" --sign "$identity" "$binary"
  codesign --verify --strict --verbose=2 "$binary"
done

# notarytool takes an archive. One zip of every binary, each under its own
# directory name so the two 6net files do not collide.
mkdir "$work/submit"
for binary in "$@"; do
  mkdir -p "$work/submit/$(basename "$(dirname "$binary")")"
  cp "$binary" "$work/submit/$(basename "$(dirname "$binary")")/"
done
ditto -c -k "$work/submit" "$work/6net.zip"

printf '%s' "$APPLE_NOTARY_KEY_P8" | base64 --decode >"$work/notary.p8"
xcrun notarytool submit "$work/6net.zip" --key "$work/notary.p8" \
  --key-id "$APPLE_NOTARY_KEY_ID" --issuer "$APPLE_NOTARY_ISSUER_ID" \
  --wait --output-format json >"$work/notary.json"
# notarytool exits 0 for a submission Apple rejected, so read the answer.
status=$(plutil -extract status raw -o - "$work/notary.json")
if [ "$status" != Accepted ]; then
  echo "sign-macos: notarisation ended as '$status'" >&2
  cat "$work/notary.json" >&2
  exit 1
fi
echo "signed and notarised: $*"
