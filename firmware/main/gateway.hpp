#pragma once

#include "device.hpp"
#include <atomic>

bool gatewayValid(const Settings& config);
bool gatewayCheck(const Settings& config);
enum class UploadResult { Empty, Sent, Retry };
UploadResult gatewayUpload(const Settings& config, const std::atomic<bool>& cancelled);
UploadResult diarynchyUpload(const Settings& config, const std::atomic<bool>& cancelled);
bool gatewayVoice(const Settings& config, const uint8_t* wav, size_t bytes, uint8_t* audio,
                  size_t capacity, std::atomic<size_t>& ready, const std::atomic<bool>& cancelled);
