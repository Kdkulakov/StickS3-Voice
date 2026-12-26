#pragma once

#include <array>
#include <cstdint>
#include <string>
#include <string_view>

constexpr int64_t macDisplayTimeout = 60'000;
constexpr int64_t macBannerDuration = 5'000;

struct MacRemoteContent {
    std::array<std::string, 3> apps;
    std::string source, title;
};

// Returns true when a new banner has been received.
bool macRemotePoll(MacRemoteContent& content);

template<class Measure>
std::array<std::string, 4> macBannerLines(std::string_view text, size_t rows, int width, Measure measure) {
    std::array<std::string, 4> lines;
    if (rows > lines.size()) rows = lines.size();
    constexpr std::string_view ellipsis = "…";
    const auto fit = [&](std::string_view remaining, int space) {
        size_t length = 0;
        while (length < remaining.size()) {
            size_t next = length + 1;
            while (next < remaining.size() && (uint8_t(remaining[next]) & 0xc0) == 0x80) ++next;
            if (measure(remaining.substr(0, next)) > space) break;
            length = next;
        }
        return length;
    };
    for (size_t row = 0; row < rows && !text.empty(); ++row) {
        const auto first = text.find_first_not_of(' ');
        if (first == std::string_view::npos) break;
        text.remove_prefix(first);
        size_t end = fit(text, width);
        if (end == text.size()) {
            lines[row] = text;
            break;
        }
        if (row + 1 == rows || end == 0) {
            end = fit(text, width - measure(ellipsis));
            lines[row] = text.substr(0, end);
            lines[row] += ellipsis;
            break;
        }
        const auto space = text.rfind(' ', end);
        if (space != std::string_view::npos && space > 0) end = space;
        lines[row] = text.substr(0, end);
        text.remove_prefix(end);
    }
    return lines;
}

class MacDisplayIdle {
public:
    bool wake(int64_t now) {
        lastActivity_ = now;
        const bool wasSleeping = sleeping_;
        sleeping_ = false;
        return wasSleeping;
    }
    bool expire(int64_t now) {
        if (sleeping_ || now - lastActivity_ < macDisplayTimeout) return false;
        sleeping_ = true;
        return true;
    }
    bool sleeping() const { return sleeping_; }
private:
    int64_t lastActivity_ = 0;
    bool sleeping_ = false;
};
