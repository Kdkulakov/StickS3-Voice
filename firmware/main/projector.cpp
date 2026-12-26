#include "projector.hpp"

#include "driver/gpio.h"
#include "driver/rmt_tx.h"
#include <array>

namespace projector {
namespace {
gpio_num_t irPin = GPIO_NUM_46;
rmt_channel_handle_t txChannel = nullptr;
rmt_encoder_handle_t txEncoder = nullptr;

void releaseTransmitter() {
    if (txChannel) {
        rmt_del_channel(txChannel);
        txChannel = nullptr;
    }
    if (txEncoder) {
        rmt_del_encoder(txEncoder);
        txEncoder = nullptr;
    }
}

bool initTransmitter() {
    if (txChannel) return true;
    rmt_tx_channel_config_t channel{};
    channel.gpio_num = irPin;
    channel.clk_src = RMT_CLK_SRC_DEFAULT;
    channel.resolution_hz = 1000000;
    channel.mem_block_symbols = 48;
    channel.trans_queue_depth = 1;
    rmt_copy_encoder_config_t copy{};
    rmt_carrier_config_t carrier{};
    carrier.frequency_hz = 38000;
    carrier.duty_cycle = 0.33f;
    if (rmt_new_tx_channel(&channel, &txChannel) == ESP_OK &&
        rmt_new_copy_encoder(&copy, &txEncoder) == ESP_OK &&
        rmt_apply_carrier(txChannel, &carrier) == ESP_OK &&
        rmt_enable(txChannel) == ESP_OK) return true;
    releaseTransmitter();
    return false;
}

rmt_symbol_word_t pulse(uint16_t mark, uint16_t space) {
    rmt_symbol_word_t symbol{};
    symbol.level0 = 1;
    symbol.duration0 = mark;
    symbol.duration1 = space;
    return symbol;
}
}

void init(int gpio) {
    irPin = static_cast<gpio_num_t>(gpio);
    gpio_set_level(irPin, 0);
    gpio_set_direction(irPin, GPIO_MODE_OUTPUT);
}

bool send(Command command, bool includeRepeat) {
    return sendNec(0, static_cast<uint8_t>(command), includeRepeat);
}

bool sendNec(uint8_t address, uint8_t code, bool includeRepeat) {
    if (!initTransmitter()) return false;
    // NEC sends the address, its inverse, the command and its inverse, LSB first.
    uint32_t frame = address | (uint32_t(address ^ 0xff) << 8) |
                     (uint32_t(code) << 16) | (uint32_t(code ^ 0xff) << 24);
    constexpr size_t frameSymbols = 34;
    std::array<rmt_symbol_word_t, frameSymbols + 3> symbols;
    symbols.front() = pulse(9000, 4500);
    for (size_t bit = 0; bit < 32; ++bit, frame >>= 1) {
        symbols[bit + 1] = pulse(560, (frame & 1) ? 1690 : 560);
    }
    symbols[frameSymbols - 1] = pulse(560, 1);
    size_t count = frameSymbols;
    if (includeRepeat) {
        // With 16 zeros and 16 ones, the full frame ends at 67,980 µs.
        // The NEC repeat starts at 108 ms. Split the 40,020 µs space
        // across two durations because an RMT duration is only 15 bits.
        rmt_symbol_word_t gap{};
        gap.duration0 = 20009;
        gap.duration1 = 20010;
        symbols[count++] = gap;
        symbols[count++] = pulse(9000, 2250);
        symbols[count++] = pulse(560, 1);
    }

    const rmt_transmit_config_t config{};
    if (rmt_transmit(txChannel, txEncoder, symbols.data(), count * sizeof(symbols[0]), &config) == ESP_OK &&
        rmt_tx_wait_all_done(txChannel, 250) == ESP_OK) return true;
    rmt_disable(txChannel);
    releaseTransmitter();
    return false;
}
}
