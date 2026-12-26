#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/prepare-firmware.sh
if [[ -z "${IDF_PATH:-}" && -r "$HOME/.espressif/tools/activate_idf_v5.5.3.sh" ]]; then
    set +u
    source "$HOME/.espressif/tools/activate_idf_v5.5.3.sh"
    set -u
fi
: "${IDF_PATH:?Activate the ESP-IDF 5.5 toolchain before building}"
export IDF_COMPONENT_CACHE_PATH="${IDF_COMPONENT_CACHE_PATH:-$PWD/.build/idf-components}"
cd firmware
exec "${IDF_PYTHON_ENV_PATH:+$IDF_PYTHON_ENV_PATH/bin/}python" "$IDF_PATH/tools/idf.py" -DIDF_TARGET=esp32s3 "$@"
