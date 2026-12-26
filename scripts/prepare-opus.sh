#!/bin/sh
set -eu
cd "$(dirname "$0")/../firmware/components/opus"
if [ -f upstream/CMakeLists.txt ]; then exit 0; fi
archive=$(mktemp)
partial=$(mktemp -d)
trap 'rm -rf "$archive" "$partial"' EXIT HUP INT TERM
curl --fail --silent --show-error --location --max-time 90 \
  https://codeload.github.com/xiph/opus/tar.gz/refs/tags/v1.5.2 -o "$archive"
tar -xf "$archive" -C "$partial" --strip-components=1
mv "$partial" upstream
