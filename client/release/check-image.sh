#!/usr/bin/env bash
# Checks that the client image holds the binary a release ships.
#
#   release/check-image.sh ROOTFS MANIFEST
#
# ROOTFS is the image as `docker buildx build --output type=local` writes it
# for two platforms: one directory each, linux_amd64 and linux_arm64. MANIFEST
# is a release's manifest.json, whose checksums are those of its binaries. The
# release workflow runs this before the only step that pushes the image, so
# what is pushed cannot differ from the files that were published.
set -euo pipefail

rootfs=${1:?usage: check-image.sh ROOTFS MANIFEST}
manifest=${2:?usage: check-image.sh ROOTFS MANIFEST}

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

for arch in amd64 arm64; do
  root=$rootfs/linux_$arch
  want=$(jq -er --arg p "linux/$arch" '.checksums[$p]' "$manifest")
  got=$(sha256 "$root/usr/local/bin/6net")
  if [ "$got" != "$want" ]; then
    echo "check-image: linux/$arch holds a 6net of $got, and the release's is $want" >&2
    exit 1
  fi
  test -s "$root/usr/share/doc/6net/LICENSE"
  grep -c 'replaced by github.com/gentility-ai/genscale' "$root/usr/share/doc/6net/THIRD-PARTY-NOTICES.txt" >/dev/null
  echo "linux/$arch: the image's 6net is the release's ($got)"
done
