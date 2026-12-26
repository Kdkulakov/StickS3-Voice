#include "gateway.hpp"

#include "esp_crt_bundle.h"
#include "esp_http_client.h"
#include "esp_random.h"
#include "esp_timer.h"
#include "mbedtls/x509_crt.h"
#include <algorithm>
#include <array>
#include <dirent.h>
#include <memory>
#include <string_view>
#include <sys/stat.h>
#include <unistd.h>

namespace {
class HTTPSRequest {
public:
    HTTPSRequest(std::string url, const std::string& token, esp_http_client_method_t method,
                 const char* ca = nullptr, int timeout = 3500)
        : url_(std::move(url)) {
        esp_http_client_config_t options = {};
        options.url = url_.c_str();
        options.cert_pem = ca;
        if (!ca) options.crt_bundle_attach = esp_crt_bundle_attach;
        options.method = method;
        options.timeout_ms = timeout;
        options.disable_auto_redirect = true;
        options.buffer_size = 4096;
        options.buffer_size_tx = 2048;
        client = esp_http_client_init(&options);
        if (client) {
            const auto auth = "Bearer " + token;
            esp_http_client_set_header(client, "Authorization", auth.c_str());
        }
    }
    ~HTTPSRequest() { if (client) esp_http_client_cleanup(client); }
    bool write(const uint8_t* data, size_t bytes, const std::atomic<bool>& cancelled) const {
        while (bytes && !cancelled) {
            int written = esp_http_client_write(client, reinterpret_cast<const char*>(data),
                                                std::min(bytes, size_t(4096)));
            if (written <= 0) return false;
            data += written;
            bytes -= written;
        }
        return bytes == 0;
    }
    bool read(uint8_t* data, size_t bytes, const std::atomic<bool>& cancelled, int64_t deadline) const {
        while (bytes && !cancelled && esp_timer_get_time() < deadline) {
            const int count = esp_http_client_read(client, reinterpret_cast<char*>(data), bytes);
            if (count == -ESP_ERR_HTTP_EAGAIN) continue;
            if (count <= 0) return false;
            data += count;
            bytes -= count;
        }
        return bytes == 0;
    }
    int status() const {
        if (esp_http_client_fetch_headers(client) < 0 && !esp_http_client_is_chunked_response(client)) return 0;
        return esp_http_client_get_status_code(client);
    }
private:
    std::string url_;
public:
    esp_http_client_handle_t client = nullptr;
};

class GatewayRequest : public HTTPSRequest {
public:
    GatewayRequest(const Settings& config, const std::string& path, esp_http_client_method_t method)
        : HTTPSRequest("https://" + config.serverHost + path, config.serverToken, method, config.serverCA.c_str()) {}

    bool success() const { return status() == 200; }
};

std::string afterUpload, afterDiarynchyUpload;

std::string nextRecording(const std::string& cursor, bool diarynchy = false) {
    std::string first, next;
    if (auto* dir = opendir("/diary")) {
        while (auto* item = readdir(dir)) {
            const std::string name(item->d_name);
            RecordingKind kind;
            if (!Diary::completedFile(name, kind) || kind == RecordingKind::Todoist ||
                (kind == RecordingKind::Diarynchy) != diarynchy ||
                access(("/diary/" + name + ".sent").c_str(), F_OK) == 0) continue;
            if (first.empty() || name < first) first = name;
            if (name > cursor && (next.empty() || name < next)) next = name;
        }
        closedir(dir);
    }
    return next.empty() ? first : next;
}

bool writeAudio(const HTTPSRequest& request, FILE* file, size_t remaining, const std::atomic<bool>& cancelled) {
    std::array<uint8_t, 2048> data;
    while (remaining && !cancelled) {
        const auto count = fread(data.data(), 1, std::min(remaining, data.size()), file);
        if (!count || !request.write(data.data(), count, cancelled)) return false;
        remaining -= count;
    }
    return remaining == 0;
}
}

bool gatewayValid(const Settings& config) {
    const auto& host = config.serverHost;
    if (host.empty() || host.size() > 253 || host.find('.') == std::string::npos ||
        host.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-") != std::string::npos ||
        host.front() == '.' || host.front() == '-' || host.back() == '.' || host.back() == '-' ||
        config.serverToken.size() != 64 || config.serverToken.find_first_not_of("0123456789abcdef") != std::string::npos ||
        config.serverCA.size() > 2000 || config.serverCA.rfind("-----BEGIN CERTIFICATE-----", 0) != 0) return false;
    mbedtls_x509_crt cert;
    mbedtls_x509_crt_init(&cert);
    const bool valid = mbedtls_x509_crt_parse(&cert, reinterpret_cast<const unsigned char*>(config.serverCA.c_str()),
                                               config.serverCA.size() + 1) == 0 &&
        mbedtls_x509_crt_get_ca_istrue(&cert) && !cert.next;
    mbedtls_x509_crt_free(&cert);
    return valid;
}

bool gatewayCheck(const Settings& config) {
    GatewayRequest request(config, "/v1/status", HTTP_METHOD_GET);
    if (!request.client || esp_http_client_open(request.client, 0) != ESP_OK || !request.success()) return false;
    char body[128] = {};
    const auto count = esp_http_client_read(request.client, body, sizeof(body) - 1);
    if (count <= 0) return false;
    const auto json = std::unique_ptr<cJSON, decltype(&cJSON_Delete)>(cJSON_Parse(body), cJSON_Delete);
    const auto role = cJSON_GetStringValue(cJSON_GetObjectItemCaseSensitive(json.get(), "role"));
    return role && std::string_view(role) == "device" &&
        cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(json.get(), "ready"));
}

UploadResult gatewayUpload(const Settings& config, const std::atomic<bool>& cancelled) {
    const auto name = nextRecording(afterUpload);
    if (name.empty()) return UploadResult::Empty;
    afterUpload = name;
    const auto filePath = "/diary/" + name;
    const auto digest = Diary::digest(filePath);
    struct stat statbuf = {};
    if (cancelled || digest.empty() || stat(filePath.c_str(), &statbuf) != 0 ||
        statbuf.st_size <= 0 || statbuf.st_size > 4 * 1024 * 1024) return UploadResult::Retry;
    std::unique_ptr<FILE, decltype(&fclose)> file(fopen(filePath.c_str(), "rb"), fclose);
    if (!file) return UploadResult::Retry;
    const auto route = (name.ends_with(".server.todo.ogg") ? "/v1/recordings/todoist/" : "/v1/recordings/diary/") +
        name.substr(0, 32);
    GatewayRequest request(config, route, HTTP_METHOD_PUT);
    if (!request.client) return UploadResult::Retry;
    esp_http_client_set_header(request.client, "Content-Type", "audio/ogg");
    esp_http_client_set_header(request.client, "X-Content-SHA256", digest.c_str());
    if (esp_http_client_open(request.client, statbuf.st_size) != ESP_OK) return UploadResult::Retry;
    if (!writeAudio(request, file.get(), statbuf.st_size, cancelled)) return UploadResult::Retry;
    if (cancelled || !request.success()) return UploadResult::Retry;
    const auto marker = filePath + ".sent";
    if (access(filePath.c_str(), F_OK) == 0) {
        if (auto* ack = fopen(marker.c_str(), "wb")) fclose(ack);
        if (access(filePath.c_str(), F_OK) != 0) unlink(marker.c_str());
    }
    return UploadResult::Sent;
}

UploadResult diarynchyUpload(const Settings& config, const std::atomic<bool>& cancelled) {
    const auto name = nextRecording(afterDiarynchyUpload, true);
    if (name.empty()) return UploadResult::Empty;
    afterDiarynchyUpload = name;
    const auto path = "/diary/" + name;
    struct stat info {};
    if (cancelled || stat(path.c_str(), &info) != 0 || info.st_size <= 0 || info.st_size > 4 * 1024 * 1024)
        return UploadResult::Retry;
    std::unique_ptr<FILE, decltype(&fclose)> file(fopen(path.c_str(), "rb"), fclose);
    if (!file) return UploadResult::Retry;

    char boundary[40];
    snprintf(boundary, sizeof(boundary), "StickS3-%08lx%08lx", (unsigned long)esp_random(), (unsigned long)esp_random());
    const auto prefix = std::string("--") + boundary +
        "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.ogg\"\r\nContent-Type: audio/ogg\r\n\r\n";
    const auto suffix = std::string("\r\n--") + boundary + "--\r\n";
    HTTPSRequest request(config.diarynchyURL, config.diarynchyToken, HTTP_METHOD_POST, nullptr, 15000);
    if (!request.client) return UploadResult::Retry;
    const auto content = std::string("multipart/form-data; boundary=") + boundary;
    const auto write = [&](const std::string& part) {
        return request.write(reinterpret_cast<const uint8_t*>(part.data()), part.size(), cancelled);
    };
    if (esp_http_client_set_header(request.client, "Content-Type", content.c_str()) != ESP_OK ||
        esp_http_client_open(request.client, prefix.size() + info.st_size + suffix.size()) != ESP_OK ||
        !write(prefix) || !writeAudio(request, file.get(), info.st_size, cancelled) || !write(suffix))
        return UploadResult::Retry;
    const int status = request.status();
    if (status < 200 || status >= 300) return UploadResult::Retry;
    file.reset();
    // Keep an acknowledged recording out of both queues if power is lost during cleanup.
    const auto delivered = path + ".sent";
    if (rename(path.c_str(), delivered.c_str()) == 0) {
        unlink(delivered.c_str());
    } else if (unlink(path.c_str()) != 0) {
        return UploadResult::Retry;
    }
    return UploadResult::Sent;
}

bool gatewayVoice(const Settings& config, const uint8_t* wav, size_t bytes, uint8_t* audio,
                  size_t capacity, std::atomic<size_t>& ready, const std::atomic<bool>& cancelled) {
    GatewayRequest request(config, "/v1/tinyai", HTTP_METHOD_POST);
    if (!request.client) return false;
    esp_http_client_set_header(request.client, "Content-Type", "audio/wav");
    if (esp_http_client_open(request.client, bytes) != ESP_OK || !request.write(wav, bytes, cancelled) ||
        !request.success()) return false;
    const auto deadline = esp_timer_get_time() + 50 * 1000000LL;
    size_t used = 0;
    uint8_t header[5];
    while (request.read(header, sizeof(header), cancelled, deadline)) {
        const size_t length = size_t(header[1]) << 24 | size_t(header[2]) << 16 | size_t(header[3]) << 8 | header[4];
        if (header[0] == 'E') return !length && used != 0;
        if (header[0] != 'A' || !length || length % 2 || length > 4096 || length > capacity - used ||
            !request.read(audio + used, length, cancelled, deadline)) return false;
        used += length;
        ready = used;
    }
    return false;
}
