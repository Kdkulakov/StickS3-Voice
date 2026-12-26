#pragma once

#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>
#include <functional>
#include "cJSON.h"

constexpr int sampleRate = 16000;
constexpr int frameSamples = 320;
constexpr int diaryMaxFrames = 10 * 60 * sampleRate / frameSamples;
constexpr int tinyMaxSamples = 90 * sampleRate;
constexpr size_t frameBytes = frameSamples * sizeof(int16_t);
constexpr size_t intercomSamples = 2 * frameSamples;

constexpr int maxWiFiProfiles = 8;
struct WiFiProfile {
    std::string ssid, password;
    bool operator==(const WiFiProfile& other) const { return ssid == other.ssid && password == other.password; }
};
struct WeatherLocation {
    std::string name;
    double latitude = 0, longitude = 0;
    bool operator==(const WeatherLocation& other) const {
        return name == other.name && latitude == other.latitude && longitude == other.longitude;
    }
};

bool decodeNetworks(const cJSON* array, const std::vector<WiFiProfile>& previous,
                    std::vector<WiFiProfile>& result);
void encodeNetworks(cJSON* object, const std::vector<WiFiProfile>& profiles, bool includePasswords);
bool decodeLocation(const cJSON* object, WeatherLocation& result);
void encodeLocation(cJSON* object, const WeatherLocation& location);

struct Settings {
    std::vector<WiFiProfile> networks;
    WeatherLocation location;
    std::string openAIKey, host;
    std::string serverHost, serverCA, serverToken;
    std::string diarynchyURL, diarynchyToken;
    int brightness = 90;
    int volume = 45;
    int voiceVolume = 65;
    bool tones = true;
};
bool validWebhook(const std::string& url);
extern Settings settings;
bool saveSettings(const Settings& updated);
bool startSpeakerTest(bool voice = false);
const char* speakerTestStatus();
int speakerVolumeLimit();

enum class RecordingKind { Diary, Todoist, ServerTodoist, Diarynchy };

class Diary {
public:
    bool init();
    bool start(RecordingKind kind = RecordingKind::Diary);
    bool append(const int16_t* pcm);
    bool finish();
    void discard();
    int count() const;
    bool room() const;
    bool space(size_t& freeBytes, size_t* capacityBytes = nullptr) const;
    static bool validID(const char* id);
    static std::string path(const char* id, RecordingKind kind = RecordingKind::Diary);
    static std::string digest(const std::string& path);
    static bool completedFile(const std::string& name, RecordingKind& kind);
private:
    bool packet(const unsigned char* data, size_t size);
    bool page(uint8_t flags, uint64_t granule);
    FILE* file_ = nullptr;
    void* encoder_ = nullptr;
    std::string id_;
    RecordingKind kind_ = RecordingKind::Diary;
    std::vector<uint8_t> body_, sizes_;
    uint32_t serial_ = 0, sequence_ = 0, frame_ = 0, samples_ = 0;
    uint16_t preskip_ = 0;
};

void usbInit();
void usbTick(bool idle);
bool usbConnected();
bool usbPairedConnected();
bool usbDiarynchySyncActive();
bool usbPairPending();
bool usbTransferActive(RecordingKind kind = RecordingKind::Diary);
void usbPairDecision(bool allow);
const char* cherryFocusID();
const char* cherrySessionID();
const char* cherryPhaseName();
const char* sosRequestID();

enum class NetworkState { Idle, Connecting, Ready, Error, Processing, Reply, Cancelled };
void networkInit();
void networkTick(bool allowBackground, bool showWeather);
void networkSettingsChanged(bool reconnect, bool keyChanged);
std::string networkSSID();
bool networkWiFiConnected();
bool networkWeatherLoading();
bool networkOpenAIAvailable();
bool networkStart(bool check = false);
void addNetworkStatus(cJSON* object);
const char* networkStage();
void networkQuestion(const uint8_t* wav, size_t bytes);
void networkCancel();
bool networkBusy();
NetworkState networkState();
const char* networkMessage();
const int16_t* networkAudio(size_t& samples);
bool networkStreamingReply();
void networkPauseUpload();
bool networkDiarynchyUploading();
bool networkRecordingUploading();
void networkDiarynchySettingsChanged();
void networkRelease();
void writeWavHeader(uint8_t* wav, uint32_t bytes);
