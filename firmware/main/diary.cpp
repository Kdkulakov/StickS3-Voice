#include "device.hpp"
#include "esp_littlefs.h"
#include "mbedtls/sha256.h"
#include "esp_random.h"
#include "esp_partition.h"
#include <algorithm>
#include <opus.h>
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>
#include <array>
#include <cstring>

namespace {
constexpr char mountPath[] = "/diary";
constexpr size_t reserve = 64 * 1024;
void appendLE(std::vector<uint8_t>& bytes, uint64_t value, int width) {
    for (int i = 0; i < width; ++i) bytes.push_back(value >> (8 * i));
}
uint32_t oggCRC(const std::vector<uint8_t>& bytes) {
    uint32_t crc = 0;
    for (uint8_t byte : bytes) {
        crc ^= uint32_t(byte) << 24;
        for (int i = 0; i < 8; ++i) crc = (crc << 1) ^ ((crc & 0x80000000) ? 0x04c11db7 : 0);
    }
    return crc;
}
}

bool Diary::init() {
    esp_vfs_littlefs_conf_t conf = {};
    conf.base_path = mountPath;
    conf.partition_label = "diary";
    if (esp_vfs_littlefs_register(&conf) != ESP_OK) {
        auto* partition = esp_partition_find_first(ESP_PARTITION_TYPE_DATA, ESP_PARTITION_SUBTYPE_ANY, "diary");
        std::array<uint8_t, 256> block{};
        for (size_t offset : {size_t(0), size_t(4096)}) {
            if (!partition || esp_partition_read(partition, offset, block.data(), block.size()) != ESP_OK ||
                !std::all_of(block.begin(), block.end(), [](uint8_t byte) { return byte == 0xff; }))
                return false;
        }
        if (esp_littlefs_format("diary") != ESP_OK || esp_vfs_littlefs_register(&conf) != ESP_OK)
            return false;
    }
    // Discard incomplete writes and acknowledgement markers with no recording.
    if (auto* dir = opendir(mountPath)) {
        while (auto* item = readdir(dir)) {
            std::string name(item->d_name);
            if (name.size() == 37 && name.substr(32) == ".part" && validID(name.substr(0, 32).c_str())) {
                unlink((std::string(mountPath) + "/" + name).c_str());
            } else if (name.ends_with(".sent")) {
                RecordingKind kind;
                const auto recording = name.substr(0, name.size() - 5);
                if (completedFile(recording, kind) &&
                    access((std::string(mountPath) + "/" + recording).c_str(), F_OK) != 0)
                    unlink((std::string(mountPath) + "/" + name).c_str());
            }
        }
        closedir(dir);
    }
    return true;
}

bool Diary::room() const {
    size_t freeBytes = 0;
    return space(freeBytes) && freeBytes > reserve;
}

bool Diary::space(size_t& freeBytes, size_t* capacityBytes) const {
    size_t capacity = 0, used = 0;
    if (esp_littlefs_info("diary", &capacity, &used) != ESP_OK || used > capacity) return false;
    freeBytes = capacity - used;
    if (capacityBytes) *capacityBytes = capacity;
    return true;
}

bool Diary::start(RecordingKind kind) {
    if (!room()) return false;
    std::array<uint8_t, 16> random{};
    esp_fill_random(random.data(), random.size());
    random[6] = (random[6] & 0x0f) | 0x40;
    random[8] = (random[8] & 0x3f) | 0x80;
    char id[33] = {};
    for (size_t i = 0; i < random.size(); ++i) snprintf(id + i * 2, 3, "%02x", random[i]);
    id_ = id;
    kind_ = kind;
    serial_ = esp_random();
    sequence_ = frame_ = samples_ = 0;
    int result = 0;
    auto* encoder = opus_encoder_create(sampleRate, 1, OPUS_APPLICATION_VOIP, &result);
    encoder_ = encoder;
    if (!encoder || result != OPUS_OK) { discard(); return false; }
    opus_int32 delay = 0;
    if (opus_encoder_ctl(encoder, OPUS_SET_BITRATE(24000)) != OPUS_OK ||
        opus_encoder_ctl(encoder, OPUS_SET_VBR(0)) != OPUS_OK ||
        opus_encoder_ctl(encoder, OPUS_SET_COMPLEXITY(1)) != OPUS_OK ||
        opus_encoder_ctl(encoder, OPUS_GET_LOOKAHEAD(&delay)) != OPUS_OK) {
        discard();
        return false;
    }
    preskip_ = delay * 3;
    file_ = fopen((std::string(mountPath) + "/" + id_ + ".part").c_str(), "wb");
    if (!file_) { discard(); return false; }
    std::vector<uint8_t> head{'O','p','u','s','H','e','a','d',1,1};
    appendLE(head, preskip_, 2);
    appendLE(head, sampleRate, 4);
    head.insert(head.end(), {0,0,0});
    std::vector<uint8_t> tags{'O','p','u','s','T','a','g','s'};
    const std::string vendor = "StickS3 Voice";
    appendLE(tags, vendor.size(), 4);
    tags.insert(tags.end(), vendor.begin(), vendor.end());
    appendLE(tags, 0, 4);
    if (!packet(head.data(), head.size()) || !page(2, 0) ||
        !packet(tags.data(), tags.size()) || !page(0, 0)) {
        discard();
        return false;
    }
    return true;
}

bool Diary::packet(const unsigned char* data, size_t size) {
    if (size >= 255 || !file_) return false;
    sizes_.push_back(size);
    body_.insert(body_.end(), data, data + size);
    return true;
}

bool Diary::page(uint8_t flags, uint64_t granule) {
    std::vector<uint8_t> bytes{'O','g','g','S',0,flags};
    appendLE(bytes, granule, 8);
    appendLE(bytes, serial_, 4);
    appendLE(bytes, sequence_++, 4);
    appendLE(bytes, 0, 4);
    bytes.push_back(sizes_.size());
    bytes.insert(bytes.end(), sizes_.begin(), sizes_.end());
    bytes.insert(bytes.end(), body_.begin(), body_.end());
    uint32_t crc = oggCRC(bytes);
    for (int i = 0; i < 4; ++i) bytes[22 + i] = crc >> (8 * i);
    sizes_.clear();
    body_.clear();
    return fwrite(bytes.data(), 1, bytes.size(), file_) == bytes.size();
}

bool Diary::append(const int16_t* pcm) {
    if (!file_ || (sizes_.size() >= 20 && !page(0, frame_ * 960ULL))) return false;
    std::array<unsigned char, 200> buffer{};
    int length = opus_encode(static_cast<OpusEncoder*>(encoder_), pcm, frameSamples, buffer.data(), buffer.size());
    if (length < 0 || !packet(buffer.data(), length)) return false;
    ++frame_;
    samples_ += frameSamples;
    return true;
}

bool Diary::finish() {
    if (!file_ || samples_ == 0) { discard(); return false; }
    uint64_t end = samples_ * 3ULL + preskip_;
    std::array<int16_t, frameSamples> silence{};
    bool ok = append(silence.data()) && page(4, end) && fflush(file_) == 0 && fsync(fileno(file_)) == 0;
    ok = fclose(file_) == 0 && ok;
    file_ = nullptr;
    opus_encoder_destroy(static_cast<OpusEncoder*>(encoder_));
    encoder_ = nullptr;
    auto temporary = std::string(mountPath) + "/" + id_ + ".part";
    if (ok) ok = rename(temporary.c_str(), path(id_.c_str(), kind_).c_str()) == 0;
    if (!ok) unlink(temporary.c_str());
    id_.clear();
    return ok;
}

void Diary::discard() {
    if (file_) fclose(file_);
    if (encoder_) opus_encoder_destroy(static_cast<OpusEncoder*>(encoder_));
    file_ = nullptr;
    encoder_ = nullptr;
    if (!id_.empty()) unlink((std::string(mountPath) + "/" + id_ + ".part").c_str());
    id_.clear();
    sizes_.clear();
    body_.clear();
}

bool Diary::validID(const char* id) {
    return id && strlen(id) == 32 && strspn(id, "0123456789abcdef") == 32;
}

std::string Diary::path(const char* id, RecordingKind kind) {
    const auto suffix = kind == RecordingKind::ServerTodoist ? ".server.todo.ogg" :
        kind == RecordingKind::Todoist ? ".todo.ogg" :
        kind == RecordingKind::Diarynchy ? ".diarynchy.ogg" : ".ogg";
    return std::string(mountPath) + "/" + id + suffix;
}

bool Diary::completedFile(const std::string& name, RecordingKind& kind) {
    const auto suffix = name.size() >= 32 ? name.substr(32) : "";
    if (suffix == ".server.todo.ogg") kind = RecordingKind::ServerTodoist;
    else if (suffix == ".todo.ogg") kind = RecordingKind::Todoist;
    else if (suffix == ".diarynchy.ogg") kind = RecordingKind::Diarynchy;
    else if (suffix == ".ogg") kind = RecordingKind::Diary;
    else return false;
    return validID(name.substr(0, 32).c_str());
}

int Diary::count() const {
    int count = 0;
    if (auto* dir = opendir(mountPath)) {
        while (auto* item = readdir(dir)) {
            RecordingKind kind;
            if (completedFile(item->d_name, kind)) ++count;
        }
        closedir(dir);
    }
    return count;
}

std::string Diary::digest(const std::string& path) {
    auto* file = fopen(path.c_str(), "rb");
    if (!file) return {};
    mbedtls_sha256_context context;
    mbedtls_sha256_init(&context);
    int result = mbedtls_sha256_starts(&context, 0);
    std::array<uint8_t, 1024> bytes{};
    size_t size;
    while (!result && (size = fread(bytes.data(), 1, bytes.size(), file)) > 0) {
        result = mbedtls_sha256_update(&context, bytes.data(), size);
    }
    std::array<uint8_t, 32> digest{};
    if (!result) result = mbedtls_sha256_finish(&context, digest.data());
    mbedtls_sha256_free(&context);
    bool ok = !result && !ferror(file);
    fclose(file);
    if (!ok) return {};
    char output[65] = {};
    for (size_t i = 0; i < digest.size(); ++i) snprintf(output + i * 2, 3, "%02x", digest[i]);
    return output;
}
