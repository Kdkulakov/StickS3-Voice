#pragma once
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>

constexpr int maxVolume = 100;
constexpr int batteryMaxVolume = 74;

constexpr uint8_t speakerVolume(int percent, bool externalPower) {
    return std::clamp(percent, 0, externalPower ? maxVolume : batteryMaxVolume) * 255 / maxVolume;
}

inline float diaryDisplayLevel(float db) {
    const float amplitude = std::clamp((db + 44.0f) / 36.0f, 0.0f, 1.0f);
    return std::pow(amplitude, 1.25f);
}

inline void normalizeSpeech(int16_t* samples, size_t count) {
    constexpr float peakLimit = 27570.0f;  // -1.5 dBFS
    constexpr float target = 8231.0f;      // -12 dBFS RMS
    constexpr float maxGain = 6.309573f;  // +16 dB
    constexpr float release = 1.0f / 1440; // about 60 ms at 24 kHz
    constexpr size_t window = 480;
    double activeEnergy = 0;
    size_t activeCount = 0;
    for (size_t start = 0; start < count; start += window) {
        const auto length = std::min(window, count - start);
        double energy = 0;
        for (size_t i = 0; i < length; ++i) {
            const int sample = samples[start + i];
            energy += double(sample) * sample;
        }
        if (energy >= 110.0 * 110.0 * length) {
            activeEnergy += energy;
            activeCount += length;
        }
    }

    const float targetGain = activeCount
        ? std::clamp(float(target / std::sqrt(activeEnergy / activeCount)), 1.0f, maxGain)
        : 1.0f;
    float gain = targetGain;
    for (size_t i = 0; i < count; ++i) {
        const int sample = samples[i];
        const float amplitude = std::abs(sample);
        gain += (targetGain - gain) * release;
        if (amplitude * gain > peakLimit) gain = peakLimit / amplitude;
        samples[i] = int16_t(std::lround(sample * gain));
    }
}
