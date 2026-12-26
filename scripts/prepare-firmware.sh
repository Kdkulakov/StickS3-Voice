#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
./scripts/prepare-opus.sh
cd firmware/components/fvad
if [ -f upstream/include/fvad.h ]; then exit 0; fi
archive=$(mktemp)
partial=$(mktemp -d)
trap 'rm -rf "$archive" "$partial"' EXIT HUP INT TERM
curl --fail --silent --show-error --location --max-time 90 \
  https://codeload.github.com/dpirch/libfvad/tar.gz/refs/tags/v1.0 -o "$archive"
tar -xf "$archive" -C "$partial" --strip-components=1
mv "$partial" upstream
