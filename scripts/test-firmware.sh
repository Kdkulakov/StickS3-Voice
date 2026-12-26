#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
json=firmware/managed_components/espressif__cjson/cJSON
mkdir "$work/freertos"
cat > "$work/freertos/FreeRTOS.h" <<'STUB'
// Single-threaded host simulation of the BLE message queue.
typedef int portMUX_TYPE;
#define portMUX_INITIALIZER_UNLOCKED 0
#define portENTER_CRITICAL(x) ((void)(x))
#define portEXIT_CRITICAL(x) ((void)(x))
STUB
cc -c "$json/cJSON.c" -o "$work/json.o"
for test in device-settings mac-remote; do
  case $test in device-settings) source=settings ;; mac-remote) source=macremote ;; esac
  c++ -std=c++17 -I"$work" -I"$json" -Ifirmware/main "tests/$test.cpp" "firmware/main/$source.cpp" "$work/json.o" -o "$work/$test"
  "$work/$test"
  echo "$test passed"
done
