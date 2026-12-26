#include "device.hpp"
#include "gateway.hpp"
#include "speech.hpp"
#include "weather.hpp"
#include "esp_crt_bundle.h"
#include "esp_event.h"
#include "esp_heap_caps.h"
#include "esp_http_client.h"
#include "esp_netif.h"
#include "esp_sntp.h"
#include "esp_timer.h"
#include "esp_websocket_client.h"
#include "esp_wifi.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "mbedtls/base64.h"
#include <algorithm>
#include <array>
#include <atomic>
#include <cstring>
#include <ctime>
#include <mutex>
#include <optional>

extern const uint8_t probeStart[] asm("_binary_openai_probe_wav_start");
extern const uint8_t probeEnd[] asm("_binary_openai_probe_wav_end");

namespace {
constexpr size_t maxReply = 48000 * 30;
constexpr char transcriptionURL[] = "https://api.openai.com/v1/audio/transcriptions";
constexpr char primaryModel[] = "gpt-transcribe";
constexpr char fallbackModel[] = "gpt-4o-mini-transcribe";
constexpr char realtimeModel[] = "gpt-realtime-2.1-mini";
constexpr time_t fallbackDeadline = 1803600000;
constexpr char voiceURL[] = "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1-mini";
constexpr char boundary[] = "StickS3Voice79d0263ffa3c";
std::atomic<NetworkState> state{NetworkState::Idle};
std::atomic<const char*> message{"idle"};
std::atomic<bool> cancelled{false}, running{false}, gotIP{false};
constexpr uint32_t availabilityLifetimeMs = 5 * 60 * 1000;
std::atomic<uint32_t> lastOpenAISuccess{0};

uint32_t uptimeMs() { return uint32_t(esp_timer_get_time() / 1000); }
Settings requestSettings;
uint8_t* audio = nullptr;
std::atomic<size_t> audioBytes{0};
std::atomic<bool> streamingReply{false};
std::atomic<uint32_t> nextUpload{0}, nextDiarynchyUpload{0};
size_t uploadRetryStep = 0, diarynchyRetryStep = 0;
bool preferDiarynchy = true;
bool initialized = false;
std::atomic<const char*> wifiStage{"idle"};
std::atomic<uint32_t> disconnects{0};
constexpr std::array<uint32_t, 5> retryDelays{15000, 30000, 60000, 120000, 300000};
std::atomic<uint32_t> nextJoin{0};
size_t retryStep = 0;
enum class Operation { Connect, Check, Reply, AutoJoin, Weather, Upload, DiarynchyUpload };
std::atomic<Operation> activeOperation{Operation::Connect};
std::optional<bool> pendingCheck;
bool isUpload(Operation operation) {
    return operation == Operation::Upload || operation == Operation::DiarynchyUpload;
}
uint32_t changeDisconnectUntil = 0;
const uint8_t* question = nullptr;
size_t questionBytes = 0;
std::atomic<const char*> stage{""};
std::atomic<const char*> transcriptionModel{""};
struct Diagnostic {
    const char* stage = "";
    const char* model = "";
    int status = 0;
    std::string code;
    std::string requestID;
};
std::mutex diagnosticLock;
Diagnostic diagnostic;

std::string safeField(const char* value) {
    if (!value || !*value || strlen(value) > 80) return {};
    std::string text(value);
    if (text.rfind("sk-", 0) == 0 || text == requestSettings.openAIKey ||
        text.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.") != std::string::npos)
        return {};
    return text;
}

void report(const char* step, const char* model = "", int status = 0,
            std::string code = {}, std::string requestID = {}) {
    std::lock_guard<std::mutex> lock(diagnosticLock);
    diagnostic = {step, model, status, code, requestID};
    stage = step;
}

void set(NetworkState next, const char* detail) {
    message = detail;
    state = next;
}
void failed(const char* detail) {
    set(cancelled ? NetworkState::Cancelled : NetworkState::Error, cancelled ? "cancelled" : detail);
}
const char* statusDetail(int code, const std::string& apiCode = {}) {
    if (apiCode == "model_not_found") return "model";
    if (apiCode == "insufficient_quota") return "quota";
    if (code == 404) return "not_found";
    if (code == 401 || code == 403) return "token";
    if (code == 429) return "rate";
    return !gotIP ? "wifi_connect" : "service_connect";
}
void wifiEvent(void*, esp_event_base_t base, int32_t id, void* data) {
    if (base == IP_EVENT && id == IP_EVENT_STA_GOT_IP) {
        gotIP = true;
        nextJoin = 0;
    }
    else if ((base == WIFI_EVENT && id == WIFI_EVENT_STA_DISCONNECTED) ||
             (base == IP_EVENT && id == IP_EVENT_STA_LOST_IP)) {
        if (base == WIFI_EVENT) {
            const auto reason = static_cast<wifi_event_sta_disconnected_t*>(data)->reason;
            wifiStage = reason == WIFI_REASON_AUTH_FAIL || reason == WIFI_REASON_4WAY_HANDSHAKE_TIMEOUT ||
                reason == WIFI_REASON_HANDSHAKE_TIMEOUT ? "auth" : "disconnected";
            ++disconnects;
        }
        if (gotIP.exchange(false)) nextJoin = 0;
        lastOpenAISuccess = 0;
    }
}
bool joinKnownNetworks() {
    if (gotIP) { retryStep = 0; return true; }
    if (!initialized || requestSettings.networks.empty() || cancelled) return false;

    while (int32_t(changeDisconnectUntil - uptimeMs()) > 0 && !cancelled) vTaskDelay(pdMS_TO_TICKS(50));
    if (cancelled) return false;
    wifi_scan_config_t scan{};
    // A blocking scan runs on the network worker, away from audio and display.
    wifiStage = "scanning";
    if (esp_wifi_scan_start(&scan, true) != ESP_OK) {
        wifiStage = "scan_failed";
        return false;
    }
    bool seen = false;
    uint16_t count = 0;
    esp_wifi_scan_get_ap_num(&count);
    struct Candidate { size_t profile; int rssi; wifi_ap_record_t ap; };
    std::vector<Candidate> candidates;
    for (uint16_t i = 0; i < count; ++i) {
        wifi_ap_record_t ap{};
        if (esp_wifi_scan_get_ap_record(&ap) != ESP_OK) break;
        for (size_t index = 0; index < requestSettings.networks.size(); ++index) {
            const auto& profile = requestSettings.networks[index];
            if (profile.ssid != reinterpret_cast<const char*>(ap.ssid)) continue;
            seen = true;
            if (profile.password.empty() != (ap.authmode == WIFI_AUTH_OPEN)) continue;
            auto current = std::find_if(candidates.begin(), candidates.end(),
                                       [index](const auto& item) { return item.profile == index; });
            if (current == candidates.end()) candidates.push_back({index, ap.rssi, ap});
            else if (ap.rssi > current->rssi) *current = {index, ap.rssi, ap};
            break;
        }
    }
    esp_wifi_clear_ap_list();
    if (candidates.empty()) wifiStage = seen ? "security" : "not_found";
    std::sort(candidates.begin(), candidates.end(), [](const auto& a, const auto& b) {
        return a.rssi != b.rssi ? a.rssi > b.rssi : a.profile < b.profile;
    });
    for (const auto& candidate : candidates) {
        if (cancelled) break;
        const auto& profile = requestSettings.networks[candidate.profile];
        wifi_config_t config{};
        memcpy(config.sta.ssid, profile.ssid.data(), profile.ssid.size());
        memcpy(config.sta.password, profile.password.data(), profile.password.size());
        memcpy(config.sta.bssid, candidate.ap.bssid, sizeof(config.sta.bssid));
        config.sta.bssid_set = true;
        config.sta.channel = candidate.ap.primary;
        config.sta.pmf_cfg.capable = true;
        const auto attempt = disconnects.load();
        wifiStage = "joining";
        if (esp_wifi_set_config(WIFI_IF_STA, &config) != ESP_OK || esp_wifi_connect() != ESP_OK) {
            wifiStage = "connect_failed";
            continue;
        }
        for (int i = 0; i < 150 && !gotIP && !cancelled && disconnects == attempt; ++i)
            vTaskDelay(pdMS_TO_TICKS(100));
        if (gotIP && !cancelled) { retryStep = 0; return true; }
        const auto beforeDisconnect = disconnects.load();
        if (esp_wifi_disconnect() == ESP_OK && beforeDisconnect == attempt) {
            for (int i = 0; i < 5 && disconnects == beforeDisconnect; ++i) vTaskDelay(pdMS_TO_TICKS(100));
        }
    }
    return false;
}

bool ensureClock() {
    if (time(nullptr) >= 1700000000) return !cancelled;
    if (!esp_sntp_enabled()) {
        esp_sntp_setoperatingmode(SNTP_OPMODE_POLL);
        esp_sntp_setservername(0, const_cast<char*>("pool.ntp.org"));
        esp_sntp_init();
    }
    for (int i = 0; i < 80 && time(nullptr) < 1700000000 && !cancelled && gotIP; ++i)
        vTaskDelay(pdMS_TO_TICKS(100));
    return time(nullptr) >= 1700000000 && !cancelled;
}

bool connect() {
    if (!initialized) { failed("wifi_init"); return false; }
    if (requestSettings.networks.empty()) { failed("configure"); return false; }
    if (!joinKnownNetworks()) { failed("wifi_connect"); return false; }
    if (!ensureClock()) { failed("clock"); return false; }
    return true;
}

struct HTTP {
    esp_http_client_handle_t client;
    std::string requestID;
    static esp_err_t event(esp_http_client_event_t* event) {
        if (event->event_id == HTTP_EVENT_ON_HEADER && event->header_key &&
            strcasecmp(event->header_key, "x-request-id") == 0)
            static_cast<HTTP*>(event->user_data)->requestID = safeField(event->header_value);
        return ESP_OK;
    }
    explicit HTTP(const char* url, esp_http_client_method_t method, int timeout) {
        esp_http_client_config_t cfg = {};
        cfg.url = url;
        cfg.crt_bundle_attach = esp_crt_bundle_attach;
        cfg.disable_auto_redirect = true;
        cfg.timeout_ms = timeout;
        cfg.method = method;
        cfg.event_handler = event;
        cfg.user_data = this;
        client = esp_http_client_init(&cfg);
        if (client) {
            auto authorization = "Bearer " + requestSettings.openAIKey;
            esp_http_client_set_header(client, "Authorization", authorization.c_str());
        }
    }
    ~HTTP() { if (client) esp_http_client_cleanup(client); }
    bool write(const char* bytes, size_t size) const {
        while (size && !cancelled) {
            int n = esp_http_client_write(client, bytes, std::min(size, size_t(8192)));
            if (n <= 0) return false;
            size -= n;
            bytes += n;
        }
        return size == 0;
    }
};

const char* jsonString(cJSON* parent, const char* key) {
    const char* value = cJSON_GetStringValue(cJSON_GetObjectItemCaseSensitive(parent, key));
    return value ? value : "";
}

struct Transcription {
    std::string text;
    std::string code;
    bool ok = false;
    int status = 0;
};

Transcription transcribeWith(const char* model, const uint8_t* input, size_t bytes) {
    report("transcription", model);
    const std::string prefix = std::string("--") + boundary +
        "\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n" + model + "\r\n--" + boundary +
        "\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n--" + boundary +
        "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"question.wav\"\r\n"
        "Content-Type: audio/wav\r\n\r\n";
    const std::string suffix = std::string("\r\n--") + boundary + "--\r\n";
    HTTP http(transcriptionURL, HTTP_METHOD_POST, 45000);
    const auto networkError = [&] {
        report("transcription", model, 0, "network", http.requestID);
        return Transcription{};
    };
    if (!http.client) return networkError();
    const std::string content = std::string("multipart/form-data; boundary=") + boundary;
    esp_http_client_set_header(http.client, "Content-Type", content.c_str());
    const auto length = prefix.size() + bytes + suffix.size();
    if (esp_http_client_open(http.client, length) != ESP_OK ||
        !http.write(prefix.data(), prefix.size()) ||
        !http.write(reinterpret_cast<const char*>(input), bytes) ||
        !http.write(suffix.data(), suffix.size()) ||
        esp_http_client_fetch_headers(http.client) < 0) return networkError();
    const int status = esp_http_client_get_status_code(http.client);
    std::string response;
    std::array<char, 1024> chunk{};
    while (!cancelled && response.size() < 32768) {
        int n = esp_http_client_read(http.client, chunk.data(), chunk.size());
        if (n < 0) {
            if (status == 200) return networkError();
            break;
        }
        if (!n) break;
        response.append(chunk.data(), n);
    }
    if (cancelled) { failed("cancelled"); return {}; }
    auto* json = cJSON_ParseWithLength(response.data(), response.size());
    std::string code = safeField(jsonString(cJSON_GetObjectItemCaseSensitive(json, "error"), "code"));
    const auto* textValue = cJSON_GetObjectItemCaseSensitive(json, "text");
    const bool valid = cJSON_IsString(textValue);
    std::string text = valid ? cJSON_GetStringValue(textValue) : "";
    cJSON_Delete(json);
    if (status == 200 && !valid) code = "invalid_response";
    report("transcription", model, status, code, http.requestID);
    if (status == 200 && valid) transcriptionModel = model;
    return {text, code, status == 200 && valid, status};
}

std::string transcribe(const uint8_t* input, size_t bytes) {
    auto result = transcribeWith(primaryModel, input, bytes);
    if (!cancelled && result.code == "model_not_found" && time(nullptr) < fallbackDeadline) {
        result = transcribeWith(fallbackModel, input, bytes);
    }
    if (!result.ok) {
        if (!cancelled) lastOpenAISuccess = 0;
        failed(statusDetail(result.status, result.code));
        return {};
    }
    const auto first = result.text.find_first_not_of(" \r\n\t");
    if (first == std::string::npos) { failed("empty"); return {}; }
    return result.text.substr(first);
}

struct VoiceSession {
    std::atomic<bool> ready{false}, done{false}, error{false};
    std::string message;
    size_t bytes = 0;
    std::atomic<int> status{0};
    std::string code;
};
void voiceMessage(VoiceSession& voice) {
    auto* json = cJSON_ParseWithLength(voice.message.data(), voice.message.size());
    if (!json) { voice.error = true; return; }
    const std::string type = jsonString(json, "type");
    if (type == "session.created") voice.ready = true;
    if (type == "response.output_audio.delta") {
        const char* delta = jsonString(json, "delta");
        size_t written = 0;
        if (mbedtls_base64_decode(audio + voice.bytes, maxReply - voice.bytes, &written,
                reinterpret_cast<const unsigned char*>(delta), strlen(delta)) != 0) {
            voice.error = true;
        } else voice.bytes += written;
    }
    if (type == "response.done") {
        const auto* response = cJSON_GetObjectItemCaseSensitive(json, "response");
        const char* status = cJSON_GetStringValue(cJSON_GetObjectItemCaseSensitive(response, "status"));
        if (!status || strcmp(status, "completed") || !voice.bytes || voice.bytes % 2) voice.error = true;
        else voice.done = true;
    }
    if (type == "error") {
        voice.code = safeField(jsonString(cJSON_GetObjectItemCaseSensitive(json, "error"), "code"));
        voice.error = true;
    }
    cJSON_Delete(json);
}
void voiceEvent(void* arg, esp_event_base_t, int32_t id, void* data) {
    auto& voice = *static_cast<VoiceSession*>(arg);
    auto* event = static_cast<esp_websocket_event_data_t*>(data);
    if (id == WEBSOCKET_EVENT_ERROR || id == WEBSOCKET_EVENT_DISCONNECTED || id == WEBSOCKET_EVENT_CLOSED) {
        if (id == WEBSOCKET_EVENT_ERROR && event && event->error_handle.esp_ws_handshake_status_code > 0)
            voice.status = event->error_handle.esp_ws_handshake_status_code;
        if (!voice.done) voice.error = true;
        return;
    }
    if (id != WEBSOCKET_EVENT_DATA || !event || cancelled || voice.error || voice.done ||
        (event->op_code != 0x01 && event->op_code != 0x00)) return;
    if (event->payload_offset == 0 && event->op_code == 0x01) voice.message.clear();
    if (event->data_len < 0 || voice.message.size() + event->data_len > 96 * 1024) {
        voice.error = true;
        return;
    }
    if (event->data_len) voice.message.append(event->data_ptr, event->data_len);
    if (event->fin && event->payload_offset + event->data_len == event->payload_len) {
        voiceMessage(voice);
        voice.message.clear();
    }
}
bool voiceReply(const std::string& transcript, bool probe = false) {
    report("realtime", realtimeModel);
    VoiceSession voice;
    const auto headers = "Authorization: Bearer " + requestSettings.openAIKey + "\r\n";
    esp_websocket_client_config_t cfg = {};
    cfg.uri = voiceURL;
    cfg.headers = headers.c_str();
    cfg.crt_bundle_attach = esp_crt_bundle_attach;
    cfg.disable_auto_reconnect = true;
    cfg.network_timeout_ms = 12000;
    cfg.task_stack = 8192;
    cfg.buffer_size = 4096;
    auto client = esp_websocket_client_init(&cfg);
    if (!client) {
        if (!cancelled) lastOpenAISuccess = 0;
        report("realtime", realtimeModel, 0, "network");
        failed("service_connect");
        return false;
    }
    esp_websocket_register_events(client, WEBSOCKET_EVENT_ANY, voiceEvent, &voice);
    if (esp_websocket_client_start(client) != ESP_OK) voice.error = true;
    auto deadline = esp_timer_get_time() + 14000000;
    while (!voice.ready && !voice.error && !cancelled && esp_timer_get_time() < deadline)
        vTaskDelay(pdMS_TO_TICKS(25));
    if (probe && voice.ready && !voice.error && !cancelled) voice.done = true;
    if (!probe && voice.ready && !voice.error && !cancelled) {
        auto* request = cJSON_CreateObject();
        cJSON_AddStringToObject(request, "type", "conversation.item.create");
        auto* item = cJSON_AddObjectToObject(request, "item");
        cJSON_AddStringToObject(item, "type", "message");
        cJSON_AddStringToObject(item, "role", "user");
        auto* items = cJSON_AddArrayToObject(item, "content");
        auto* text = cJSON_CreateObject();
        cJSON_AddStringToObject(text, "type", "input_text");
        cJSON_AddStringToObject(text, "text", transcript.c_str());
        cJSON_AddItemToArray(items, text);
        auto* encoded = cJSON_PrintUnformatted(request);
        cJSON_Delete(request);
        static constexpr char reply[] = R"({"type":"response.create","response":{"output_modalities":["audio"],"instructions":"Answer in the language of the question. Speak plainly in at most 45 words.","audio":{"output":{"format":{"type":"audio/pcm","rate":24000},"voice":"marin"}},"max_output_tokens":800}})";
        if (!encoded ||
            esp_websocket_client_send_text(client, encoded, strlen(encoded), pdMS_TO_TICKS(5000)) < 0 ||
            esp_websocket_client_send_text(client, reply, sizeof(reply) - 1, pdMS_TO_TICKS(5000)) < 0)
            voice.error = true;
        cJSON_free(encoded);
    }
    deadline = esp_timer_get_time() + 45000000;
    while (voice.ready && !voice.done && !voice.error && !cancelled && esp_timer_get_time() < deadline)
        vTaskDelay(pdMS_TO_TICKS(25));
    esp_websocket_client_stop(client);
    esp_websocket_client_destroy(client);
    if (cancelled || !voice.done || voice.error) {
        if (!cancelled) lastOpenAISuccess = 0;
        if (voice.code.empty() && !voice.status) voice.code = "network";
        report("realtime", realtimeModel, voice.status, voice.code);
        failed(statusDetail(voice.status, voice.code));
        return false;
    }
    report("realtime", realtimeModel, 101);
    lastOpenAISuccess = uptimeMs() | 1;
    audioBytes = voice.bytes;
    return true;
}



void run(void* argument) {
    const auto operation = static_cast<Operation>(reinterpret_cast<intptr_t>(argument));
    if (operation == Operation::AutoJoin) {
        if (!joinKnownNetworks()) {
            nextJoin = uptimeMs() + retryDelays[retryStep];
            retryStep = std::min(retryStep + 1, retryDelays.size() - 1);
        }
    } else if (operation == Operation::Weather) {
        if (ensureClock() && gotIP) fetchWeather(requestSettings.location);
        else weatherDelay();
    } else if (isUpload(operation)) {
        const bool diarynchy = operation == Operation::DiarynchyUpload;
        auto& next = diarynchy ? nextDiarynchyUpload : nextUpload;
        auto& retry = diarynchy ? diarynchyRetryStep : uploadRetryStep;
        const auto upload = diarynchy ? diarynchyUpload : gatewayUpload;
        const auto outcome = ensureClock() && !cancelled ? upload(requestSettings, cancelled) : UploadResult::Retry;
        if (outcome == UploadResult::Retry && !cancelled) {
            next = uptimeMs() + retryDelays[retry];
            retry = std::min(retry + 1, retryDelays.size() - 1);
        } else {
            retry = 0;
            next = uptimeMs() + (outcome == UploadResult::Empty ? 5000 : 1000);
        }
    } else if (operation != Operation::Reply) {
        const bool connected = connect();
        if (connected && requestSettings.serverHost.empty() && requestSettings.openAIKey.empty()) {
            failed("configure");
        } else if (connected) {
            bool ready = true;
            if (operation == Operation::Check) {
                if (!requestSettings.serverHost.empty()) {
                    ready = gatewayCheck(requestSettings);
                    report("server", "", ready ? 200 : 0, ready ? "" : "network");
                    if (ready) lastOpenAISuccess = uptimeMs() | 1;
                    else failed("server");
                } else {
                    auto transcript = transcribe(probeStart, size_t(probeEnd - probeStart));
                    ready = !transcript.empty() && voiceReply(transcript, true);
                }
            }
            if (ready) {
                if (cancelled) failed("cancelled");
                else set(NetworkState::Ready, "connected");
            }
        }
    } else if (!gotIP) {
        failed("wifi_connect");
    } else if (!requestSettings.serverHost.empty()) {
        audio = static_cast<uint8_t*>(heap_caps_malloc(maxReply, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
        audioBytes = 0;
        streamingReply = true;
        if (!audio) failed("memory");
        else if (gatewayVoice(requestSettings, question, questionBytes, audio, maxReply, audioBytes, cancelled)) {
            lastOpenAISuccess = uptimeMs() | 1;
            set(NetworkState::Reply, "connected");
        } else {
            report("server", "", 0, "network");
            failed("server");
        }
    } else {
        auto transcript = transcribe(question, questionBytes);
        if (!transcript.empty()) {
            audio = static_cast<uint8_t*>(heap_caps_malloc(maxReply, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
            audioBytes = 0;
            if (!audio) failed("memory");
            else if (voiceReply(transcript)) {
                normalizeSpeech(reinterpret_cast<int16_t*>(audio), audioBytes / 2);
                set(NetworkState::Reply, "connected");
            }
        }
    }
    running = false;
    vTaskDelete(nullptr);
}
void launch(Operation operation) {
    const bool reply = operation == Operation::Reply;
    cancelled = false;
    activeOperation = operation;
    running = true;
    const bool background = operation == Operation::AutoJoin || operation == Operation::Weather ||
        isUpload(operation);
    if (!background) {
        report("");
        transcriptionModel = "";
        set(reply ? NetworkState::Processing : NetworkState::Connecting, reply ? "processing" : "connecting");
    }
    if (xTaskCreate(run, "voice_network", 8192, reinterpret_cast<void*>(static_cast<intptr_t>(operation)), 3, nullptr) != pdPASS) {
        running = false;
        if (operation == Operation::Weather) weatherDelay();
        else if (operation == Operation::Upload) nextUpload = uptimeMs() + retryDelays[0];
        else if (operation == Operation::DiarynchyUpload) nextDiarynchyUpload = uptimeMs() + retryDelays[0];
        else if (operation == Operation::AutoJoin) nextJoin = uptimeMs() + retryDelays[0];
        else failed("memory");
    }
}
void putLE(uint8_t* buffer, uint32_t value, int size) {
    for (int i = 0; i < size; ++i) buffer[i] = uint8_t(value >> (i * 8));
}
}

void networkInit() {
    if (esp_netif_init() != ESP_OK || esp_event_loop_create_default() != ESP_OK) return;
    if (!esp_netif_create_default_wifi_sta()) return;
    wifi_init_config_t config = WIFI_INIT_CONFIG_DEFAULT();
    if (esp_wifi_init(&config) != ESP_OK) return;
    esp_event_handler_register(IP_EVENT, IP_EVENT_STA_GOT_IP, wifiEvent, nullptr);
    esp_event_handler_register(IP_EVENT, IP_EVENT_STA_LOST_IP, wifiEvent, nullptr);
    esp_event_handler_register(WIFI_EVENT, WIFI_EVENT_STA_DISCONNECTED, wifiEvent, nullptr);
    esp_wifi_set_storage(WIFI_STORAGE_RAM);
    esp_wifi_set_mode(WIFI_MODE_STA);
    initialized = esp_wifi_start() == ESP_OK;
}
void networkSettingsChanged(bool reconnect, bool keyChanged) {
    if (reconnect || keyChanged) lastOpenAISuccess = 0;
    nextUpload = 0;
    nextDiarynchyUpload = 0;
    if (reconnect || !gotIP) {
        const bool disconnecting = gotIP.exchange(false) && initialized && esp_wifi_disconnect() == ESP_OK;
        changeDisconnectUntil = disconnecting ? uptimeMs() + 500 : uptimeMs();
        nextJoin = changeDisconnectUntil;
        retryStep = 0;
    }
    report("");
    transcriptionModel = "";
    set(NetworkState::Idle, "idle");
}

bool networkWiFiConnected() { return gotIP.load(); }
std::string networkSSID() {
    wifi_ap_record_t ap{};
    if (!gotIP || esp_wifi_sta_get_ap_info(&ap) != ESP_OK) return {};
    return reinterpret_cast<const char*>(ap.ssid);
}
bool networkWeatherLoading() { return running && activeOperation == Operation::Weather; }

bool networkOpenAIAvailable() {
    const auto confirmed = lastOpenAISuccess.load();
    return networkWiFiConnected() && confirmed && uint32_t((uptimeMs() | 1) - confirmed) < availabilityLifetimeMs;
}

void networkTick(bool allowBackground, bool showWeather) {
    if (running) return;
    if (pendingCheck.has_value()) {
        const bool check = *pendingCheck;
        pendingCheck.reset();
        networkStart(check);
    } else if (initialized && allowBackground && !gotIP && !settings.networks.empty() &&
               (!nextJoin || int32_t(uptimeMs() - nextJoin) >= 0)) {
        requestSettings = settings;
        launch(Operation::AutoJoin);
    } else if (showWeather && gotIP && !settings.location.name.empty() && weatherDue()) {
        requestSettings = settings;
        launch(Operation::Weather);
    } else if (allowBackground && gotIP) {
        const auto due = [](uint32_t deadline) { return !deadline || int32_t(uptimeMs() - deadline) >= 0; };
        const bool gatewayReady = !settings.serverHost.empty() && due(nextUpload);
        const bool diarynchyReady = !settings.diarynchyURL.empty() && !settings.diarynchyToken.empty() && due(nextDiarynchyUpload) &&
            !usbDiarynchySyncActive();
        if (!gatewayReady && !diarynchyReady) return;
        requestSettings = settings;
        const bool diarynchy = diarynchyReady && (!gatewayReady || preferDiarynchy);
        preferDiarynchy = !diarynchy;
        launch(diarynchy ? Operation::DiarynchyUpload : Operation::Upload);
    }
}
void networkPauseUpload() {
    if (running && isUpload(activeOperation)) cancelled = true;
}
bool networkDiarynchyUploading() {
    return running && activeOperation == Operation::DiarynchyUpload;
}
bool networkRecordingUploading() { return running && isUpload(activeOperation); }
void networkDiarynchySettingsChanged() {
    if (networkDiarynchyUploading()) cancelled = true;
    nextDiarynchyUpload = 0;
}
bool networkStart(bool check) {
    if (running) {
        const auto operation = activeOperation.load();
        if (pendingCheck.has_value() ||
            (operation != Operation::AutoJoin && operation != Operation::Weather && !isUpload(operation)))
            return false;
        networkPauseUpload();
        pendingCheck = check;
        set(NetworkState::Connecting, "connecting");
        return true;
    }
    networkRelease();
    requestSettings = settings;
    launch(check ? Operation::Check : Operation::Connect);
    return true;
}

void networkQuestion(const uint8_t* wav, size_t bytes) {
    if (running) return;
    question = wav;
    questionBytes = bytes;
    launch(Operation::Reply);
}
void networkCancel() {
    pendingCheck.reset();
    const auto operation = activeOperation.load();
    if (operation != Operation::AutoJoin && operation != Operation::Weather) cancelled = true;
}
bool networkBusy() { return running; }
NetworkState networkState() {
    auto current = state.load();
    if (current == NetworkState::Processing && streamingReply && audioBytes >= 9600) return NetworkState::Reply;
    if (running && !isUpload(activeOperation) && (current == NetworkState::Ready || current == NetworkState::Reply))
        return current == NetworkState::Ready ? NetworkState::Connecting : NetworkState::Processing;
    return current;
}
const char* networkMessage() {
    if (state == NetworkState::Ready && !gotIP) return "wifi_connect";
    return message.load();
}
const char* networkStage() { return stage.load(); }
void addNetworkStatus(cJSON* object) {
    const bool connected = gotIP.load();
    cJSON_AddBoolToObject(object, "wifiConnected", connected);
    cJSON_AddStringToObject(object, "wifiStage", connected ? "online" : !initialized ? "init_failed" :
        settings.networks.empty() ? "unconfigured" : wifiStage.load());
    const auto operation = activeOperation.load();
    cJSON_AddBoolToObject(object, "checking", (running && operation == Operation::Check) || pendingCheck.value_or(false));
    const auto ssid = networkSSID();
    if (!ssid.empty()) cJSON_AddStringToObject(object, "activeSSID", ssid.c_str());
    if (const auto* model = transcriptionModel.load(); *model)
        cJSON_AddStringToObject(object, "transcriptionModel", model);
    std::lock_guard<std::mutex> lock(diagnosticLock);
    if (!*diagnostic.stage) return;
    auto* api = cJSON_AddObjectToObject(object, "api");
    cJSON_AddStringToObject(api, "stage", diagnostic.stage);
    cJSON_AddStringToObject(api, "model", diagnostic.model);
    if (diagnostic.status) cJSON_AddNumberToObject(api, "status", diagnostic.status);
    if (!diagnostic.code.empty()) cJSON_AddStringToObject(api, "code", diagnostic.code.c_str());
    if (!diagnostic.requestID.empty()) cJSON_AddStringToObject(api, "requestID", diagnostic.requestID.c_str());
}
const int16_t* networkAudio(size_t& samples) {
    samples = audioBytes / 2;
    return reinterpret_cast<int16_t*>(audio);
}
bool networkStreamingReply() { return streamingReply; }
void networkRelease() {
    if (running) return;
    streamingReply = false;
    free(audio);
    audio = nullptr;
    audioBytes = 0;
}
void writeWavHeader(uint8_t* wav, uint32_t bytes) {
    memcpy(wav, "RIFF", 4);
    putLE(wav + 4, bytes + 36, 4);
    memcpy(wav + 8, "WAVEfmt ", 8);
    putLE(wav + 16, 16, 4);
    putLE(wav + 20, 1, 2);
    putLE(wav + 22, 1, 2);
    putLE(wav + 24, sampleRate, 4);
    putLE(wav + 28, sampleRate * 2, 4);
    putLE(wav + 32, 2, 2);
    putLE(wav + 34, 16, 2);
    memcpy(wav + 36, "data", 4);
    putLE(wav + 40, bytes, 4);
}
