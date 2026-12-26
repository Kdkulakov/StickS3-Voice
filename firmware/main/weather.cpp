#include "weather.hpp"
#include "esp_crt_bundle.h"
#include "esp_http_client.h"
#include "esp_timer.h"
#include "nvs.h"
#include <array>
#include <cmath>
#include <cstring>

#include <mutex>

namespace {
constexpr auto refreshSeconds = 3600;
constexpr auto expirySeconds = 86400;
constexpr auto retryMicros = 5LL * 60 * 1000000;
std::mutex lock;
Forecast cached;
int64_t lastAttempt = -retryMicros;

bool temperature(const cJSON* parent, const char* field, int& result, int index = -1) {
    auto* number = cJSON_GetObjectItemCaseSensitive(parent, field);
    if (index >= 0) number = cJSON_GetArrayItem(number, index);
    if (!cJSON_IsNumber(number) || !std::isfinite(number->valuedouble) ||
        number->valuedouble < -100 || number->valuedouble > 100) return false;
    result = std::lround(number->valuedouble);
    return true;
}

bool dateValid(const char* date) {
    if (!date || strlen(date) != 10) return false;
    for (int i = 0; i < 10; ++i)
        if (i == 4 || i == 7 ? date[i] != '-' : date[i] < '0' || date[i] > '9') return false;
    return true;
}

void persist(const Forecast& data, const WeatherLocation& location) {
    nvs_handle_t store;
    if (nvs_open("stickvoice", NVS_READWRITE, &store) != ESP_OK) return;
    auto* object = cJSON_CreateObject();
    encodeLocation(object, location);
    cJSON_AddNumberToObject(object, "fetched", data.fetched);
    cJSON_AddNumberToObject(object, "temperature", data.temperature);
    cJSON_AddNumberToObject(object, "code", data.code);
    cJSON_AddNumberToObject(object, "low", data.low);
    cJSON_AddNumberToObject(object, "high", data.high);
    cJSON_AddStringToObject(object, "date", data.date.c_str());
    char* text = cJSON_PrintUnformatted(object);
    if (text && nvs_set_str(store, "weather", text) == ESP_OK) nvs_commit(store);
    cJSON_free(text);
    cJSON_Delete(object);
    nvs_close(store);
}
}

void weatherInit() {
    nvs_handle_t store;
    if (settings.location.name.empty() || nvs_open("stickvoice", NVS_READONLY, &store) != ESP_OK) return;
    std::array<char, 512> text{};
    size_t size = text.size();
    if (nvs_get_str(store, "weather", text.data(), &size) == ESP_OK) {
        auto* object = cJSON_Parse(text.data());
        const auto* stamp = cJSON_GetObjectItemCaseSensitive(object, "fetched");
        const auto* date = cJSON_GetStringValue(cJSON_GetObjectItemCaseSensitive(object, "date"));
        WeatherLocation location;
        Forecast result;
        if (decodeLocation(cJSON_GetObjectItemCaseSensitive(object, "location"), location) &&
            location == settings.location && dateValid(date) && cJSON_IsNumber(stamp) &&
            stamp->valuedouble >= 1700000000 && stamp->valuedouble <= 4102444800 &&
            temperature(object, "temperature", result.temperature) && temperature(object, "code", result.code) &&
            temperature(object, "low", result.low) && temperature(object, "high", result.high)) {
            result.date = date;
            result.fetched = time_t(stamp->valuedouble);
            cached = result;
        }
        cJSON_Delete(object);
    }
    nvs_close(store);
}

bool weatherDue() {
    std::lock_guard<std::mutex> guard(lock);
    const auto epoch = time(nullptr);
    return esp_timer_get_time() - lastAttempt >= retryMicros &&
        (!cached.fetched || epoch < cached.fetched || epoch - cached.fetched >= refreshSeconds);
}

bool weatherReading(Forecast& result, unsigned& ageMinutes) {
    std::lock_guard<std::mutex> guard(lock);
    const auto epoch = time(nullptr);
    if (!cached.fetched || epoch < cached.fetched || epoch - cached.fetched > expirySeconds) return false;
    ageMinutes = unsigned(epoch - cached.fetched) / 60;
    result = cached;
    return true;
}

void weatherLocationChanged() {
    std::lock_guard<std::mutex> guard(lock);
    cached = {};
    lastAttempt = -retryMicros;
}

void weatherDelay() {
    std::lock_guard<std::mutex> guard(lock);
    lastAttempt = esp_timer_get_time();
}

bool fetchWeather(const WeatherLocation& location) {
    weatherDelay();
    char url[384];
    snprintf(url, sizeof(url), "https://api.open-meteo.com/v1/forecast?latitude=%.5f&longitude=%.5f"
        "&current=temperature_2m,weather_code&daily=temperature_2m_min,temperature_2m_max"
        "&timezone=auto&forecast_days=2", location.latitude, location.longitude);
    esp_http_client_config_t config = {};
    config.url = url;
    config.crt_bundle_attach = esp_crt_bundle_attach;
    config.disable_auto_redirect = true;
    config.timeout_ms = 4500;
    auto* client = esp_http_client_init(&config);
    if (!client) return false;
    const bool opened = esp_http_client_open(client, 0) == ESP_OK &&
                        esp_http_client_fetch_headers(client) >= 0 &&
                        esp_http_client_get_status_code(client) == 200;
    std::string response;
    std::array<char, 512> chunk{};
    bool complete = false;
    while (opened && response.size() < 4096) {
        const int read = esp_http_client_read(client, chunk.data(), chunk.size());
        if (read <= 0) { complete = read == 0 && esp_http_client_is_complete_data_received(client); break; }
        response.append(chunk.data(), read);
    }
    esp_http_client_cleanup(client);
    if (!complete) return false;
    auto* json = cJSON_ParseWithLength(response.data(), response.size());
    const auto* current = cJSON_GetObjectItemCaseSensitive(json, "current");
    const auto* daily = cJSON_GetObjectItemCaseSensitive(json, "daily");
    const auto* date = cJSON_GetStringValue(cJSON_GetArrayItem(cJSON_GetObjectItemCaseSensitive(daily, "time"), 1));
    Forecast result;
    const bool valid = dateValid(date) && temperature(current, "temperature_2m", result.temperature) &&
        temperature(current, "weather_code", result.code) && temperature(daily, "temperature_2m_min", result.low, 1) &&
        temperature(daily, "temperature_2m_max", result.high, 1) && result.low <= result.high;
    if (valid) result.date = date;
    cJSON_Delete(json);
    if (!valid) return false;
    result.fetched = time(nullptr);
    {
        std::lock_guard<std::mutex> guard(lock);
        cached = result;
    }
    persist(result, location);
    return true;
}
