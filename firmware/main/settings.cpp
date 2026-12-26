#include "device.hpp"
#include <algorithm>
#include <cmath>
#include <cstring>

namespace {

bool networkValid(const std::string& ssid, const std::string& password) {
    return !ssid.empty() && ssid.size() <= 32 &&
           (password.empty() || (password.size() >= 8 && password.size() <= 63 &&
             std::all_of(password.begin(), password.end(), [](unsigned char ch) { return ch >= 32 && ch <= 126; })));
}
}

bool decodeNetworks(const cJSON* array, const std::vector<WiFiProfile>& previous,
                    std::vector<WiFiProfile>& result) {
    if (!cJSON_IsArray(array) || cJSON_GetArraySize(array) > maxWiFiProfiles) return false;
    std::vector<WiFiProfile> parsed;
    cJSON* item;
    cJSON_ArrayForEach(item, array) {
        if (!cJSON_IsObject(item)) return false;
        const auto* ssid = cJSON_GetStringValue(cJSON_GetObjectItemCaseSensitive(item, "ssid"));
        const auto* passwordField = cJSON_GetObjectItemCaseSensitive(item, "password");
        if (!ssid || (passwordField && !cJSON_IsString(passwordField))) return false;
        if (std::any_of(parsed.begin(), parsed.end(), [&](const auto& entry) { return entry.ssid == ssid; })) return false;
        const auto existing = std::find_if(previous.begin(), previous.end(),
            [&](const auto& entry) { return entry.ssid == ssid; });
        if (!passwordField && existing == previous.end()) return false;
        WiFiProfile profile{ssid, passwordField ? cJSON_GetStringValue(passwordField) : existing->password};
        if (!networkValid(profile.ssid, profile.password)) return false;
        parsed.push_back(std::move(profile));
    }
    result = std::move(parsed);
    return true;
}

void encodeNetworks(cJSON* object, const std::vector<WiFiProfile>& profiles, bool includePasswords) {
    auto* array = cJSON_AddArrayToObject(object, "networks");
    for (const auto& network : profiles) {
        auto* row = cJSON_CreateObject();
        cJSON_AddStringToObject(row, "ssid", network.ssid.c_str());
        if (includePasswords) cJSON_AddStringToObject(row, "password", network.password.c_str());
        else cJSON_AddBoolToObject(row, "hasPassword", !network.password.empty());
        cJSON_AddItemToArray(array, row);
    }
}

bool decodeLocation(const cJSON* object, WeatherLocation& result) {
    if (cJSON_IsNull(object)) { result = {}; return true; }
    const auto* name = cJSON_GetStringValue(cJSON_GetObjectItemCaseSensitive(object, "name"));
    const auto* latitude = cJSON_GetObjectItemCaseSensitive(object, "latitude");
    const auto* longitude = cJSON_GetObjectItemCaseSensitive(object, "longitude");
    if (!name || !*name || strlen(name) > 100 || !cJSON_IsNumber(latitude) || !cJSON_IsNumber(longitude) ||
        !std::isfinite(latitude->valuedouble) || !std::isfinite(longitude->valuedouble) ||
        std::abs(latitude->valuedouble) > 90 || std::abs(longitude->valuedouble) > 180) return false;
    result = {name, latitude->valuedouble, longitude->valuedouble};
    return true;
}

void encodeLocation(cJSON* object, const WeatherLocation& location) {
    if (location.name.empty()) { cJSON_AddNullToObject(object, "location"); return; }
    auto* city = cJSON_AddObjectToObject(object, "location");
    cJSON_AddStringToObject(city, "name", location.name.c_str());
    cJSON_AddNumberToObject(city, "latitude", location.latitude);
    cJSON_AddNumberToObject(city, "longitude", location.longitude);
}

bool validWebhook(const std::string& url) {
    if (url.size() > 1024 || url.rfind("https://", 0) != 0 ||
        url.find_first_of("#\\") != std::string::npos ||
        !std::all_of(url.begin(), url.end(), [](unsigned char c) { return c > 32 && c < 127; })) return false;
    const auto authority = url.substr(8, url.find_first_of("/?", 8) - 8);
    return !authority.empty() && authority.front() != ':' &&
        authority.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.:-") == std::string::npos;
}
