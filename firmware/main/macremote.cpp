#include "macremote.hpp"
#include "btshoot.h"
#include "cJSON.h"
#include "freertos/FreeRTOS.h"
#include <cstring>
#include <memory>

namespace {
constexpr size_t maxMessage = 512;
portMUX_TYPE lock = portMUX_INITIALIZER_UNLOCKED;
std::array<std::array<char, maxMessage + 1>, 4> inbox;
unsigned readAt = 0, writeAt = 0, count = 0;
size_t length = 0;
bool assembling = false;

bool appendFrame(const uint8_t* data, size_t size) {
    const uint8_t frame = data[0];
    if (frame == 1 || frame == 4) {
        length = 0;
        assembling = true;
    }
    if (!assembling || frame < 1 || frame > 4 || length + size - 1 > maxMessage) {
        assembling = false;
        return false;
    }
    auto& message = inbox[writeAt];
    std::memcpy(message.data() + length, data + 1, size - 1);
    length += size - 1;
    if (frame == 3 || frame == 4) {
        message[length] = 0;
        writeAt = (writeAt + 1) % inbox.size();
        count++;
        assembling = false;
    }
    return true;
}

bool readMessage(std::array<char, maxMessage + 1>& message) {
    portENTER_CRITICAL(&lock);
    const bool ready = count > 0;
    if (ready) {
        message = inbox[readAt];
        readAt = (readAt + 1) % inbox.size();
        count--;
    }
    portEXIT_CRITICAL(&lock);
    return ready;
}

bool parseText(const cJSON* node, size_t maximum, std::string& text) {
    const char* raw = cJSON_GetStringValue(node);
    if (!raw || strlen(raw) > maximum) return false;
    text = raw;
    return true;
}
}

bool mac_remote_write(const uint8_t* data, size_t size) {
    if (size < 2 || std::memchr(data + 1, 0, size - 1)) return false;
    portENTER_CRITICAL(&lock);
    const bool accepted = count < inbox.size() && appendFrame(data, size);
    portEXIT_CRITICAL(&lock);
    return accepted;
}

void mac_remote_reset() {
    portENTER_CRITICAL(&lock);
    readAt = writeAt = count = 0;
    assembling = false;
    length = 0;
    portEXIT_CRITICAL(&lock);
}

bool macRemotePoll(MacRemoteContent& content) {
    std::array<char, maxMessage + 1> message;
    bool banner = false;
    while (readMessage(message)) {
        const auto release = [](cJSON* value) { cJSON_Delete(value); };
        std::unique_ptr<cJSON, decltype(release)> json(cJSON_ParseWithOpts(message.data(), nullptr, true), release);
        if (!json) continue;
        if (const auto* apps = cJSON_GetObjectItemCaseSensitive(json.get(), "apps")) {
            std::array<std::string, 3> labels;
            if (!cJSON_IsArray(apps) || cJSON_GetArraySize(apps) != labels.size()) continue;
            bool valid = true;
            for (size_t slot = 0; slot < labels.size(); ++slot)
                valid = parseText(cJSON_GetArrayItem(apps, slot), 36, labels[slot]) && valid;
            if (valid) content.apps = std::move(labels);
        } else {
            std::string source, title;
            if (parseText(cJSON_GetObjectItemCaseSensitive(json.get(), "source"), 48, source) &&
                parseText(cJSON_GetObjectItemCaseSensitive(json.get(), "title"), 160, title) && !title.empty()) {
                content.source = std::move(source);
                content.title = std::move(title);
                banner = true;
            }
        }
    }
    return banner;
}
