#include "device.hpp"
#include "esp_app_desc.h"
#include "gateway.hpp"
#include "projector.hpp"
#include "btshoot.h"
#include "weather.hpp"
#include "speech.hpp"
#include "driver/usb_serial_jtag.h"
#include "esp_timer.h"
#include "mbedtls/base64.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <dirent.h>
#include <string_view>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#include <utility>

namespace {
constexpr size_t chunkSize = 1536;
constexpr int64_t connectedWindow = 3500000;
std::string buffer, pendingHost, activeID;
bool dropping = false;
RecordingKind activeKind = RecordingKind::Diary;
int64_t lastRequest = -connectedWindow, pairingUntil = 0, lastTransfer = -connectedWindow;
int64_t lastAuthorizedRequest = -connectedWindow;
int64_t lastDiarynchySync = -connectedWindow;

const char* value(cJSON* json, const char* key) {
    const char* data = cJSON_GetStringValue(cJSON_GetObjectItemCaseSensitive(json, key));
    return data ? data : "";
}
bool number(cJSON* json, const char* key, double& value) {
    auto* entry = cJSON_GetObjectItemCaseSensitive(json, key);
    if (!cJSON_IsNumber(entry) || !std::isfinite(entry->valuedouble)) return false;
    value = entry->valuedouble;
    return true;
}
void reply(cJSON* object) {
    auto* text = cJSON_PrintUnformatted(object);
    if (text) {
        std::string line(text);
        line += '\n';
        usb_serial_jtag_write_bytes(line.c_str(), line.size(), pdMS_TO_TICKS(70));
        cJSON_free(text);
    }
    cJSON_Delete(object);
}
cJSON* envelope(int seq, bool success) {
    auto* object = cJSON_CreateObject();
    cJSON_AddNumberToObject(object, "seq", seq);
    cJSON_AddBoolToObject(object, "ok", success);
    return object;
}
void fail(int seq, const char* reason) {
    auto* message = envelope(seq, false);
    cJSON_AddStringToObject(message, "error", reason);
    reply(message);
}
bool validHost(const std::string& host) {
    return host.size() == 64 && host.find_first_not_of("0123456789abcdef") == std::string::npos;
}
bool authorized(cJSON* request, const std::string& saved = settings.host) {
    const char* token = value(request, "host");
    if (saved.empty() || strlen(token) != saved.size()) return false;
    unsigned int diff = 0;
    for (size_t i = 0; i < saved.size(); ++i) diff |= token[i] ^ saved[i];
    return diff == 0;
}
void list(int seq, bool includeTodoist, bool includeServer, bool includeDiarynchy) {
    if (includeDiarynchy) lastDiarynchySync = esp_timer_get_time();
    const bool diarynchyReady = includeDiarynchy && !networkDiarynchyUploading();
    auto* message = envelope(seq, true);
    auto* notes = cJSON_AddArrayToObject(message, "notes");
    if (auto* dir = opendir("/diary")) {
        while (auto* item = readdir(dir)) {
            std::string name(item->d_name);
            std::string id = name.substr(0, 32);
            RecordingKind kind;
            if (!Diary::completedFile(name, kind)) continue;
            if (kind == RecordingKind::Diarynchy ? !diarynchyReady :
                (kind != RecordingKind::Diary && !includeTodoist)) continue;
            const bool server = kind == RecordingKind::ServerTodoist ||
                (kind == RecordingKind::Diary && !settings.serverHost.empty());
            if (server && !includeServer) continue;
            struct stat info {};
            if (stat(Diary::path(id.c_str(), kind).c_str(), &info) != 0) continue;
            auto* note = cJSON_CreateObject();
            cJSON_AddStringToObject(note, "id", id.c_str());
            if (kind == RecordingKind::Diarynchy) cJSON_AddStringToObject(note, "kind", "diarynchy");
            else if (kind != RecordingKind::Diary) cJSON_AddStringToObject(note, "kind", "todoist");
            if (server) cJSON_AddBoolToObject(note, "server", true);
            cJSON_AddNumberToObject(note, "bytes", info.st_size);
            cJSON_AddNumberToObject(note, "time", info.st_mtime);
            cJSON_AddItemToArray(notes, note);
            if (cJSON_GetArraySize(notes) == 20) break;
        }
        closedir(dir);
    }
    reply(message);
}
void diarynchyConfig(int seq, cJSON* request) {
    const std::string token = value(request, "token");
    const std::string url = value(request, "url");
    const bool clear = cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(request, "clear"));
    if ((clear ? (!url.empty() || !token.empty()) : (!validWebhook(url) || token.empty())) ||
        token.size() > 256 ||
        token.find_first_not_of("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~+/=") != std::string::npos)
        return fail(seq, "invalid_settings");
    if (url != settings.diarynchyURL || token != settings.diarynchyToken) {
        auto next = settings;
        next.diarynchyURL = url;
        next.diarynchyToken = token;
        if (!saveSettings(next)) return fail(seq, "save_failed");
        networkDiarynchySettingsChanged();
    }
    reply(envelope(seq, true));
}
void metadata(int seq, const char* id, RecordingKind kind) {
    const auto digest = Diary::digest(Diary::path(id, kind));
    if (digest.empty()) return fail(seq, "missing_note");
    activeID = id;
    activeKind = kind;
    lastTransfer = esp_timer_get_time();
    auto* message = envelope(seq, true);
    cJSON_AddStringToObject(message, "sha256", digest.c_str());
    reply(message);
}
void chunk(int seq, const char* id, RecordingKind kind, cJSON* request) {
    double offset;
    if (!number(request, "offset", offset) || offset < 0 || offset > 4194304 || trunc(offset) != offset)
        return fail(seq, "invalid_offset");
    auto* file = fopen(Diary::path(id, kind).c_str(), "rb");
    if (!file) return fail(seq, "missing_note");
    std::array<unsigned char, chunkSize> data{};
    bool ok = fseek(file, long(offset), SEEK_SET) == 0;
    auto read = ok ? fread(data.data(), 1, data.size(), file) : 0;
    ok = ok && !ferror(file);
    fclose(file);
    if (!ok || !read) return fail(seq, "read_failed");
    std::array<unsigned char, chunkSize * 4 / 3 + 1> encoded{};
    size_t written = 0;
    if (mbedtls_base64_encode(encoded.data(), encoded.size(), &written, data.data(), read) != 0)
        return fail(seq, "encode_failed");
    lastTransfer = esp_timer_get_time();
    auto* message = envelope(seq, true);
    cJSON_AddNumberToObject(message, "offset", offset);
    cJSON_AddStringToObject(message, "data", reinterpret_cast<char*>(encoded.data()));
    reply(message);
}
void apply(int seq, cJSON* request) {
    auto next = settings;
    if (auto* networks = cJSON_GetObjectItemCaseSensitive(request, "networks")) {
        if (!decodeNetworks(networks, settings.networks, next.networks)) return fail(seq, "invalid_settings");
    } else if (auto* legacy = cJSON_GetObjectItemCaseSensitive(request, "ssid")) {
        if (!cJSON_IsString(legacy)) return fail(seq, "invalid_settings");
        if (!*legacy->valuestring) {
            if (!next.networks.empty()) next.networks.erase(next.networks.begin());
        } else {
            const auto old = next.networks.empty() ? WiFiProfile{} : next.networks.front();
            const auto* replacement = cJSON_GetObjectItemCaseSensitive(request, "password");
            if (replacement && !cJSON_IsString(replacement)) return fail(seq, "invalid_settings");
            const WiFiProfile first{legacy->valuestring, replacement ? replacement->valuestring : old.password};
            if (next.networks.empty()) next.networks.push_back(first);
            else next.networks.front() = first;
            auto* candidate = cJSON_CreateObject();
            encodeNetworks(candidate, next.networks, true);
            const bool valid = decodeNetworks(cJSON_GetObjectItemCaseSensitive(candidate, "networks"), {}, next.networks);
            cJSON_Delete(candidate);
            if (!valid) return fail(seq, "invalid_settings");
        }
    }
    if (auto* location = cJSON_GetObjectItemCaseSensitive(request, "location")) {
        if (!decodeLocation(location, next.location)) return fail(seq, "invalid_settings");
    }
    if (cJSON_HasObjectItem(request, "openAIKey")) {
        auto* key = cJSON_GetObjectItemCaseSensitive(request, "openAIKey");
        if (!cJSON_IsString(key)) return fail(seq, "invalid_settings");
        if (!next.serverHost.empty() && *key->valuestring) return fail(seq, "server_enabled");
        next.openAIKey = key->valuestring;
    }
    double brightness, volume, voiceVolume = next.voiceVolume;
    if (cJSON_HasObjectItem(request, "voiceVolume") &&
        (!number(request, "voiceVolume", voiceVolume) || voiceVolume < 0 || voiceVolume > maxVolume))
        return fail(seq, "invalid_settings");
    const auto& key = next.openAIKey;
    const bool validKey = key.empty() || (key.size() >= 24 && key.size() <= 256 && key.rfind("sk-", 0) == 0 &&
        key.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") == std::string::npos);
    if (!validKey ||
        !number(request, "brightness", brightness) || brightness < 10 || brightness > 100 ||
        !number(request, "volume", volume) || volume < 0 || volume > maxVolume) return fail(seq, "invalid_settings");
    next.brightness = int(brightness);
    next.volume = int(volume);
    next.voiceVolume = int(voiceVolume);
    next.tones = cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(request, "tones"));
    const bool wifiChanged = next.networks != settings.networks;
    const bool locationChanged = !(next.location == settings.location);
    const bool keyChanged = next.openAIKey != settings.openAIKey;
    if ((wifiChanged || keyChanged || locationChanged) && networkBusy()) return fail(seq, "busy");
    const auto active = wifiChanged ? networkSSID() : std::string{};
    const auto current = std::find_if(settings.networks.begin(), settings.networks.end(),
                                     [&](const auto& profile) { return profile.ssid == active; });
    const bool reconnect = wifiChanged && networkWiFiConnected() &&
        (current == settings.networks.end() || std::find(next.networks.begin(), next.networks.end(), *current) == next.networks.end());
    if (!saveSettings(next)) return fail(seq, "save_failed");
    if (wifiChanged || keyChanged) networkSettingsChanged(reconnect, keyChanged);
    if (locationChanged) weatherLocationChanged();
    reply(envelope(seq, true));
}
void serverConfig(int seq, cJSON* request) {
    if (networkBusy()) {
        networkPauseUpload();
        return fail(seq, "busy");
    }
    auto next = settings;
    next.serverHost = value(request, "serverHost");
    next.serverCA = value(request, "serverCA");
    next.serverToken = value(request, "serverToken");
    if (!gatewayValid(next) || (!settings.serverHost.empty() && settings.serverHost != next.serverHost))
        return fail(seq, "invalid_settings");
    next.openAIKey.clear();
    if (!saveSettings(next)) return fail(seq, "save_failed");
    networkSettingsChanged(false, true);
    reply(envelope(seq, true));
}
void status(int seq) {
    auto* message = envelope(seq, true);
    cJSON_AddStringToObject(message, "ssid", settings.networks.empty() ? "" : settings.networks.front().ssid.c_str());
    encodeNetworks(message, settings.networks, false);
    encodeLocation(message, settings.location);
    cJSON_AddBoolToObject(message, "supportsServer", true);
    if (!settings.serverHost.empty()) cJSON_AddStringToObject(message, "serverHost", settings.serverHost.c_str());
    cJSON_AddBoolToObject(message, "hasKey", !settings.openAIKey.empty());
    cJSON_AddNumberToObject(message, "brightness", settings.brightness);
    cJSON_AddNumberToObject(message, "volume", settings.volume);
    cJSON_AddNumberToObject(message, "voiceVolume", settings.voiceVolume);
    cJSON_AddNumberToObject(message, "volumeMax", maxVolume);
    cJSON_AddNumberToObject(message, "volumeLimit", speakerVolumeLimit());
    cJSON_AddBoolToObject(message, "tones", settings.tones);
    cJSON_AddStringToObject(message, "wifi", networkMessage());
    addNetworkStatus(message);
    cJSON_AddStringToObject(message, "speakerTest", speakerTestStatus());
    cJSON_AddStringToObject(message, "cherryFocus", cherryFocusID());
    cJSON_AddStringToObject(message, "cherrySession", cherrySessionID());
    cJSON_AddStringToObject(message, "cherryPhase", cherryPhaseName());
    cJSON_AddStringToObject(message, "sosRequest", sosRequestID());
    cJSON_AddStringToObject(message, "macBluetooth", mac_ble_status());
    cJSON_AddBoolToObject(message, "projectorReady", projector::keyboardReady());
    reply(message);
}

void projectorKey(int seq, cJSON* request) {
    using projector::Command;
    constexpr std::pair<std::string_view, Command> keys[]{
        {"up", Command::Up}, {"down", Command::Down}, {"left", Command::Left},
        {"right", Command::Right}, {"ok", Command::OK},
    };
    if (!projector::keyboardReady()) return fail(seq, "projector_inactive");
    const std::string_view key(value(request, "key"));
    for (const auto& [name, command] : keys) {
        if (key != name) continue;
        if (!projector::sendKeyboardCommand(command)) return fail(seq, "projector_ir_failed");
        return reply(envelope(seq, true));
    }
    fail(seq, "projector_key");
}

void dispatch(cJSON* request, bool idle) {
    double sequence;
    if (!number(request, "seq", sequence) || sequence < 1 || sequence > 1000000000) return;
    const int seq = int(sequence);
    const std::string command(value(request, "cmd"));
    if (command == "hello") {
        lastRequest = esp_timer_get_time();
        const bool paired = authorized(request);
        if (paired) lastAuthorizedRequest = lastRequest;
        auto* message = envelope(seq, true);
        cJSON_AddStringToObject(message, "device", "StickS3 Voice");
        cJSON_AddNumberToObject(message, "version", 1);
        cJSON_AddBoolToObject(message, "supportsDiarynchy", true);
        cJSON_AddBoolToObject(message, "supportsWebhookURL", true);
        cJSON_AddStringToObject(message, "firmwareVersion", esp_app_get_description()->version);
        cJSON_AddStringToObject(message, "macBluetooth", mac_ble_status());
        cJSON_AddBoolToObject(message, "paired", paired);
        cJSON_AddBoolToObject(message, "hasPairing", !settings.host.empty());
        cJSON_AddBoolToObject(message, "pairPending", usbPairPending());
        reply(message);
        return;
    }
    if (command == "pair") {
        if (!idle || usbPairPending() || !settings.host.empty())
            return fail(seq, "pair_unavailable");
        std::string proposed(value(request, "host"));
        if (!validHost(proposed)) return fail(seq, "invalid_host");
        pendingHost = proposed;
        pairingUntil = esp_timer_get_time() + 20000000;
        reply(envelope(seq, true));
        return;
    }
    if (!authorized(request)) return fail(seq, "not_paired");
    lastRequest = lastAuthorizedRequest = esp_timer_get_time();
    if (command == "status") return status(seq);
    if (command == "projector_key") return projectorKey(seq, request);
    if (!idle) return fail(seq, "busy");
    if (command == "server_config") return serverConfig(seq, request);
    if (command == "diarynchy_config") return diarynchyConfig(seq, request);
    if (command == "config") return apply(seq, request);
    if (command == "speaker" || command == "voice") {
        const bool voice = command == "voice";
        if (voice ? !settings.voiceVolume : !settings.tones || !settings.volume)
            return fail(seq, voice ? "voice_muted" : "sound_muted");
        if (!startSpeakerTest(voice)) return fail(seq, "busy");
        return reply(envelope(seq, true));
    }
    if (command == "wifi") {
        if (!networkStart(true)) return fail(seq, "busy");
        return reply(envelope(seq, true));
    }
    if (command == "time") {
        double stamp;
        if (!number(request, "epoch", stamp) || stamp < 1700000000 || stamp > 4102444800)
            return fail(seq, "invalid_time");
        timeval now {time_t(stamp), 0};
        settimeofday(&now, nullptr);
        return reply(envelope(seq, true));
    }
    if (command == "list") return list(seq, cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(request, "includeTodoist")),
                                    cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(request, "includeServer")),
                                    cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(request, "includeDiarynchy")));
    const char* id = value(request, "id");
    if (!Diary::validID(id)) return fail(seq, "invalid_id");
    RecordingKind kind = RecordingKind::Diary;
    if (auto* field = cJSON_GetObjectItemCaseSensitive(request, "kind")) {
        const auto* key = cJSON_GetStringValue(field);
        if (key && strcmp(key, "diarynchy") == 0) {
            kind = RecordingKind::Diarynchy;
            lastDiarynchySync = esp_timer_get_time();
            if (networkDiarynchyUploading()) return fail(seq, "busy");
        } else if (key && strcmp(key, "todoist") == 0) {
            kind = cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(request, "server")) ?
                RecordingKind::ServerTodoist : RecordingKind::Todoist;
        } else return fail(seq, "invalid_kind");
    }
    if (kind == RecordingKind::Diary && !settings.serverHost.empty() &&
        !cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(request, "includeServer")))
        return fail(seq, "server_enabled");
    if (command == "metadata") return metadata(seq, id, kind);
    if (command == "chunk" && activeID == id && activeKind == kind) return chunk(seq, id, kind, request);
    if (command == "commit") {
        const auto path = Diary::path(id, kind);
        const auto digest = Diary::digest(path);
        if (digest.empty()) {
            struct stat info {};
            if (stat(path.c_str(), &info) != 0 && errno == ENOENT) return reply(envelope(seq, true));
            return fail(seq, "read_failed");
        }
        if (digest != value(request, "sha256")) return fail(seq, "checksum");
        if (unlink(path.c_str()) != 0) return fail(seq, "delete_failed");
        unlink((path + ".sent").c_str());
        activeID.clear();
        return reply(envelope(seq, true));
    }
    fail(seq, "unknown_command");
}
}

void usbInit() {
    usb_serial_jtag_driver_config_t config = {};
    config.tx_buffer_size = 4096;
    config.rx_buffer_size = 4096;
    usb_serial_jtag_driver_install(&config);
}
bool usbConnected() {
    return usb_serial_jtag_is_connected() && esp_timer_get_time() - lastRequest < connectedWindow;
}
bool usbPairedConnected() {
    return usb_serial_jtag_is_connected() && esp_timer_get_time() - lastAuthorizedRequest < connectedWindow;
}
bool usbDiarynchySyncActive() {
    return usbConnected() && esp_timer_get_time() - lastDiarynchySync < connectedWindow;
}
bool usbPairPending() { return !pendingHost.empty() && esp_timer_get_time() < pairingUntil; }
bool usbTransferActive(RecordingKind kind) {
    return (activeKind == kind || (kind == RecordingKind::Todoist && activeKind == RecordingKind::ServerTodoist)) && !activeID.empty() && usbConnected() && esp_timer_get_time() - lastTransfer < connectedWindow;
}
void usbPairDecision(bool allow) {
    if (allow && usbPairPending()) {
        auto next = settings;
        next.host = pendingHost;
        saveSettings(next);
    }
    pairingUntil = 0;
    pendingHost.clear();
}
void usbTick(bool idle) {
    if (!usb_serial_jtag_is_connected()) {
        buffer.clear();
        dropping = false;
        activeID.clear();
        lastAuthorizedRequest = -connectedWindow;
        lastDiarynchySync = -connectedWindow;
        usbPairDecision(false);
        return;
    }
    std::array<char, 512> incoming{};
    int bytes = usb_serial_jtag_read_bytes(incoming.data(), incoming.size(), 0);
    for (int i = 0; i < bytes; ++i) {
        const char byte = incoming[i];
        if (byte == '\n') {
            if (!dropping && !buffer.empty()) {
                auto* json = cJSON_Parse(buffer.c_str());
                if (json) { dispatch(json, idle); cJSON_Delete(json); }
            }
            buffer.clear();
            dropping = false;
        } else if (!dropping) {
            if (buffer.size() == 4096) { buffer.clear(); dropping = true; }
            else if (byte != '\r') buffer += byte;
        }
    }
}
