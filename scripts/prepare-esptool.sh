#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
case "$1" in
  arm64) arch=arm64; digest=ba332671130939e2e6db90c2784488f7e62a1459b0fe3c5ec66e9a366821de7a ;;
  x86_64) arch=amd64; digest=910bb64fe39a84c792752701293c8aa294faeef229fe8705ecd6955b01db3778 ;;
  *) exit 1 ;;
esac
mkdir -p .build/release "$2"
archive=.build/release/$arch.tgz
if [ ! -f "$archive" ]; then
  curl -fLsS --retry 3 "https://github.com/espressif/esptool/releases/download/v5.4.0/esptool-v5.4.0-macos-$arch.tar.gz" -o "$archive.part"
  mv "$archive.part" "$archive"
fi
echo "$digest  $archive" | shasum -a 256 -c -
tar -xzf "$archive" -C "$2" --strip-components 1 "esptool-macos-$arch/esptool"
chmod +x "$2/esptool"
