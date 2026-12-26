#pragma once

#include <cstdint>

class Countdown {
public:
    int remaining(int64_t now) const {
        const auto milliseconds = running() ? deadline_ - now : paused_;
        return milliseconds > 0 ? int((milliseconds + 999) / 1000) : 0;
    }
    bool running() const { return deadline_ != 0; }
    void reset(int seconds) {
        deadline_ = 0;
        paused_ = int64_t(seconds) * 1000;
    }
    void start(int64_t now) { deadline_ = now + paused_; }
    bool pause(int64_t now) {
        if (!running() || now >= deadline_) return false;
        paused_ = deadline_ - now;
        deadline_ = 0;
        return true;
    }
    bool expire(int64_t now) {
        if (!running() || now < deadline_) return false;
        reset(0);
        return true;
    }
private:
    int64_t deadline_ = 0;
    int64_t paused_ = 0;
};

class CherryTimer {
public:
    static constexpr int focusSeconds = 25 * 60;
    static constexpr int breakSeconds = 5 * 60;
    enum class Phase { Ready, Focus, Break };

    void start(int64_t now) {
        phase_ = Phase::Focus;
        deadline_ = now + int64_t(focusSeconds) * 1000;
    }
    void reset() { phase_ = Phase::Ready; }
    Phase phase() const { return phase_; }
    int remaining(int64_t now) const {
        if (phase_ == Phase::Ready) return focusSeconds;
        return deadline_ > now ? int((deadline_ - now + 999) / 1000) : 0;
    }
    bool advance(int64_t now) {
        if (phase_ == Phase::Ready || now < deadline_) return false;
        // Keep the schedule tied to the original deadlines even after a delayed tick.
        constexpr int64_t focus = int64_t(focusSeconds) * 1000;
        constexpr int64_t rest = int64_t(breakSeconds) * 1000;
        const bool wasFocus = phase_ == Phase::Focus;
        deadline_ += ((now - deadline_) / (focus + rest)) * (focus + rest);
        deadline_ += wasFocus ? rest : focus;
        phase_ = wasFocus ? Phase::Break : Phase::Focus;
        if (now >= deadline_) {
            phase_ = wasFocus ? Phase::Focus : Phase::Break;
            deadline_ += wasFocus ? focus : rest;
        }
        return true;
    }
private:
    Phase phase_ = Phase::Ready;
    int64_t deadline_ = 0;
};
