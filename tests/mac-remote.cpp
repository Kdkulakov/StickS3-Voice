#include "macremote.hpp"
#include "btshoot.h"
#include <algorithm>
#include <cassert>
#include <vector>

void send(const std::string& json, size_t payload) {
    for (size_t offset = 0; offset < json.size(); offset += payload) {
        const size_t end = std::min(offset + payload, json.size());
        const uint8_t marker = offset == 0 ? (end == json.size() ? 4 : 1) : (end == json.size() ? 3 : 2);
        std::vector<uint8_t> frame{marker};
        frame.insert(frame.end(), json.begin() + offset, json.begin() + end);
        assert(mac_remote_write(frame.data(), frame.size()));
    }
}

int main() {
    const auto width = [](std::string_view text) {
        return std::count_if(text.begin(), text.end(), [](char byte) { return (uint8_t(byte) & 0xc0) != 0x80; });
    };
    const auto lines = macBannerLines("Скоро начнётся встреча", 3, 9, width);
    assert(lines[0] == "Скоро" && lines[1] == "начнётся" && lines[2] == "встреча");
    const auto shortBanner = macBannerLines("Начинается", 1, 6, width);
    assert(shortBanner[0] == "Начин…" && width(shortBanner[0]) == 6);

    MacDisplayIdle screen;
    assert(!screen.wake(100));
    assert(!screen.expire(60'099));
    assert(screen.expire(60'100) && screen.sleeping());
    assert(!screen.expire(60'200));

    MacRemoteContent content;
    mac_remote_reset();
    send(R"({"apps":["Календарь","","Safari"]})", 19);
    assert(!macRemotePoll(content));
    assert(content.apps[0] == "Календарь" && content.apps[1].empty() && content.apps[2] == "Safari");
    assert(screen.sleeping());
    send(R"({"source":"Почта","title":"Новое письмо"})", 19);
    assert(macRemotePoll(content) && content.source == "Почта" && content.title == "Новое письмо");
    assert(screen.wake(61'000));
    assert(!screen.expire(120'999));
    assert(screen.expire(121'000));
    assert(screen.wake(122'000));
    assert(!screen.wake(122'001));

    assert(mac_remote_write(reinterpret_cast<const uint8_t*>("\x01{"), 2));
    mac_remote_reset();
    assert(!mac_remote_write(reinterpret_cast<const uint8_t*>("\x03}"), 2));
    send(R"({"apps":["Only one"]})", 180);
    assert(!macRemotePoll(content) && content.apps[2] == "Safari");
    send(R"({"source":"Mac","title":""})", 180);
    assert(!macRemotePoll(content) && content.title == "Новое письмо");
}
