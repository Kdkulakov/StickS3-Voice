#include "../firmware/main/device.hpp"
#include "../firmware/main/speech.hpp"
#include <array>
#include <cassert>
#include <memory>

using Json = std::unique_ptr<cJSON, decltype(&cJSON_Delete)>;

int main() {
    assert(validWebhook("https://example.org/voice?key=test"));
    for (auto url : {"", "https://", "https:///path", "http://example.org", "https://a@b", "https://a/#b", "https://a/\r\n"}) assert(!validWebhook(url));
    std::vector<WiFiProfile> existing{{"Home", "example-pass"}, {"Guest", ""}};
    std::vector<WiFiProfile> profiles;
    const auto parse = [](const char* text) { return Json(cJSON_Parse(text), cJSON_Delete); };
    assert(decodeNetworks(parse(R"([{"ssid":"Guest"},{"ssid":"Home"},{"ssid":"Cafe","password":""}])").get(),
                          existing, profiles));
    assert(profiles.size() == 3 && profiles[1] == existing[0]);
    assert(!decodeNetworks(parse(R"([{"ssid":"Home"},{"ssid":"Home","password":"another-pass"}])").get(),
                           existing, profiles));
    assert(!decodeNetworks(parse(R"([{"ssid":"New"}])").get(), existing, profiles));
    assert(!decodeNetworks(parse(R"([{"ssid":"Home","password":"short"}])").get(), existing, profiles));
    assert(profiles.size() == 3 && profiles[1].password == "example-pass");
    assert(decodeNetworks(parse(R"([{"ssid":"Home","password":""}])").get(), existing, profiles));
    assert(profiles.size() == 1 && profiles[0].password.empty());
    assert(decodeNetworks(parse("[]").get(), existing, profiles) && profiles.empty());

    Json status(cJSON_CreateObject(), cJSON_Delete);
    encodeNetworks(status.get(), existing, false);
    const auto* first = cJSON_GetArrayItem(cJSON_GetObjectItemCaseSensitive(status.get(), "networks"), 0);
    assert(!cJSON_HasObjectItem(first, "password"));
    assert(cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(first, "hasPassword")));

    WeatherLocation city;
    assert(decodeLocation(parse(R"({"name":"Test","latitude":41,"longitude":-70})").get(), city));
    assert(city.name == "Test" && city.latitude == 41 && city.longitude == -70);
    assert(!decodeLocation(parse(R"({"name":"Test","latitude":95,"longitude":-70})").get(), city));
    assert(decodeLocation(parse("null").get(), city) && city.name.empty());

    static_assert(speakerVolume(100, true) == 255);
    static_assert(speakerVolume(100, false) == speakerVolume(74, true));
    static_assert(speakerVolume(65, false) == speakerVolume(65, true));
    static_assert(speakerVolume(0, true) == 0);

    assert(diaryDisplayLevel(-80.0f) == 0.0f);
    assert(diaryDisplayLevel(-44.0f) == 0.0f);
    assert(diaryDisplayLevel(-38.0f) > 0.0f);
    assert(diaryDisplayLevel(-38.0f) < diaryDisplayLevel(-25.0f));
    assert(diaryDisplayLevel(-20.0f) > 0.5f);
    assert(diaryDisplayLevel(-8.0f) == 1.0f);

    std::array<int16_t, 9600> speech{};
    for (size_t i = 480; i < speech.size(); ++i) speech[i] = i % 2 ? -400 : 400;
    normalizeSpeech(speech.data(), speech.size());
    assert(speech[479] == 0 && speech[480] == 2524 && speech[481] == -2524);
    for (size_t i = 480; i < speech.size(); ++i) speech[i] = i % 2 ? -500 : 500;
    speech[480] = INT16_MIN;
    normalizeSpeech(speech.data(), speech.size());
    assert(speech[480] == -27570);
    assert(speech[481] > -600 && speech.back() < -3000);
    speech.fill(0);
    normalizeSpeech(speech.data(), speech.size());
    assert(speech.back() == 0);
}
