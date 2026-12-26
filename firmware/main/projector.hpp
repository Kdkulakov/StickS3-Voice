#pragma once

#include <cstdint>

namespace projector {
// The NEC command bytes for the Magcubic HY300/HY320 remote (profile 13).
// https://github.com/irplus-remote/irplus-codes.github.io/issues/666
// Focus labels are documented in the h713 projector keymap, patch 0329.
enum class Command : uint8_t {
    Up = 0x03,
    Down = 0x02,
    Left = 0x0e,
    Right = 0x1a,
    OK = 0x07,
    Back = 0x5c,
    Home = 0x48,
    Menu = 0x13,
    VolumeUp = 0x0b,
    VolumeDown = 0x58,
    Mute = 0x01,
    FocusUp = 0x98,
    FocusDown = 0x93,
    Mouse = 0x82,
    Power = 0x14,
};

void init(int gpio = 46);
bool send(Command command, bool includeRepeat = false);
bool sendNec(uint8_t address, uint8_t code, bool includeRepeat);
bool keyboardReady();
bool sendKeyboardCommand(Command command);
}
