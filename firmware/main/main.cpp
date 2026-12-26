#include "device.hpp"
#include "btshoot.h"
#include "weather.hpp"
#include "speech.hpp"
#include "timers.hpp"
#include "macremote.hpp"
#include "projector.hpp"
#include "M5Unified.h"
#include "DisplayFonts.hpp"
extern "C" {
#include "fvad.h"
}
#include "freertos/queue.h"
#include "esp_heap_caps.h"
#include "esp_timer.h"
#include "esp_random.h"
#include "nvs_flash.h"
#include "nvs.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <memory>
#include <string_view>
#include <opus.h>

Settings settings;

namespace {
constexpr uint32_t background = 0x07111d;
constexpr uint32_t card = 0x13243a;
constexpr uint32_t ink = 0xf0f7ff;
constexpr uint32_t muted = 0xa9bed1;
constexpr uint32_t coral = 0xff806d;
constexpr uint32_t mint = 0x72ebff;
constexpr uint32_t dim = 0x263b55;
constexpr int width = 135, height = 240;
constexpr int landscapeWidth = height, landscapeHeight = width;
constexpr int tileSize = 84;
constexpr int scrollDuration = 160;
constexpr uint32_t tinyAccent = 0xc3a4ff;
enum class Screen { Menu, Info, BtShoot, Timer, Cherry, SOS, Mac, MacReset, Intercom, Record, Discard, Connect, Listen, SendPrompt, Accepted, Processing, Reply, Notice, Projector };
Screen screen = Screen::Menu;
constexpr int defaultMenuRotation = 1;
int menuRotation = defaultMenuRotation;
M5Canvas canvas(&M5.Display);
Diary diary;
bool storageReady = false;
enum class Mode { Diary, Diarynchy, TinyAI, Todoist, BtShoot, Info, Timer, Cherry, SOS, Mac, Intercom, Projector, Count };
Mode selection = Mode::Diary;
constexpr uint32_t cherryAccent = 0xff718c;
enum class TimerState { Ready, Running, Paused, Done };
TimerState timerState = TimerState::Ready;
int timerMinutes = 5;
Countdown countdown;
CherryTimer cherry;
char cherryFocus[17] = "", cherrySession[17] = "", sosRequest[17] = "";
MacRemoteContent macContent;
MacDisplayIdle macDisplay;
int macSelection = 0, macPin = -1;
bool macLinkShown = false;
int64_t macBannerUntil = 0;
enum class IntercomState { Ready, Starting, Sending, Ending };
IntercomState intercomState = IntercomState::Ready;
bool intercomHoldBlocked = false, intercomMicError = false;
struct ProjectorTile {
    projector::Command command;
    const char* title;
    int dx = 0, dy = 0;
};
constexpr ProjectorTile projectorTiles[]{
    {projector::Command::Up, "Вверх", 0, -1},
    {projector::Command::Down, "Вниз", 0, 1},
    {projector::Command::Left, "Влево", -1, 0},
    {projector::Command::Right, "Вправо", 1, 0},
    {projector::Command::OK, "OK"},
    {projector::Command::Back, "Назад"},
    {projector::Command::Home, "Домой"},
    {projector::Command::Menu, "Меню"},
    {projector::Command::VolumeUp, "Звук +"},
    {projector::Command::VolumeDown, "Звук -"},
    {projector::Command::Mute, "Без звука"},
    {projector::Command::FocusUp, "Фокус +"},
    {projector::Command::FocusDown, "Фокус -"},
    {projector::Command::Mouse, "Курсор"},
    {projector::Command::Power, "Питание"},
};
int projectorSelection = 0;
bool projectorSendError = false;
bool projectorIgnoreRelease = false;
std::unique_ptr<OpusEncoder, decltype(&opus_encoder_destroy)> intercomEncoder{nullptr, opus_encoder_destroy};
uint8_t intercomSession = 0, intercomSequence = 0;
int64_t selectionAt = 0;
float scrollFrom = 0;
int64_t opened = 0, micAt = 0, peakAt = 0, lastDraw = 0, speakerAt = 0;
int64_t quietStarted = 0;
int diaryFrames = 0, voiceFrames = 0, totalSamples = 0;
float level = 0, peak = 0;
constexpr int waveRows = 60;
std::array<uint8_t, waveRows> diaryWave{};
int waveHead = 0;
float wavePeak = 0;
constexpr size_t micBlockSamples = 4 * frameSamples;
using MicBlock = std::array<int16_t, micBlockSamples>;
std::array<MicBlock, 2> micBuffers{};
QueueHandle_t micQueue = nullptr;
Fvad* vad = nullptr;
int firstSpeech = -1, lastSpeech = 0;
bool speakerEnabled = false;
bool feedbackPlayed = false, replyStarted = false;
constexpr int speakerWarmupMs = 1000;
constexpr int cueRate = 22050;
constexpr int cueLengthMs = 500;
constexpr int cueLeadMs = 170;
constexpr int cueDrainMs = 70;
int64_t cueEndsAt = 0;
enum class SpeakerTest { Idle, Pending, Playing, Done, Failed };
SpeakerTest speakerTest = SpeakerTest::Idle;
bool testVoice = false;
bool voicePlaying = false;
int16_t* voiceSample = nullptr;
int64_t speakerPowerCheckedAt = 0;
alignas(int16_t) extern const uint8_t voiceTestStart[] asm("_binary_voice_test_pcm_start");
extern const uint8_t voiceTestEnd[] asm("_binary_voice_test_pcm_end");
uint8_t* wav = nullptr;
const int16_t* replyPCM = nullptr;
size_t replySamples = 0, replyQueued = 0;
const char* notice = "";
const char* noticeDetail = "";
bool noticeError = false;
bool noticeLandscape = false;
int64_t noticeLength = 0;

int64_t now() { return esp_timer_get_time() / 1000; }
void change(Screen next) {
    screen = next;
    opened = now();
    projector_ble_screen(next == Screen::Projector);
}
bool recording() { return screen == Screen::Record || screen == Screen::Discard; }
bool listening() { return screen == Screen::Listen; }
bool timerScreen() { return screen == Screen::Timer || screen == Screen::Cherry; }
bool landscapeScreen() {
    return !recording() && screen != Screen::BtShoot &&
        (screen != Screen::Notice || noticeLandscape);
}
int rotationForAcceleration(float x, float y, float z, int current, int lastLandscape) {
    const float magnitudeSquared = x * x + y * y + z * z;
    if (magnitudeSquared < 0.75f * 0.75f || magnitudeSquared > 1.25f * 1.25f) return current;
    // M5Unified remaps the StickS3 BMI270 axes to X right and Y up in rotation 0.
    const float horizontal = std::abs(x), vertical = std::abs(y);
    if (vertical >= 0.60f && vertical - horizontal >= 0.20f) return y > 0 ? 0 : 2;
    if (horizontal >= 0.60f && horizontal - vertical >= 0.20f) return x > 0 ? 1 : 3;
    if (horizontal <= 0.30f && vertical <= 0.30f) return lastLandscape;
    return current;
}
void updateMenuRotation() {
    static int64_t lastSample = -40, candidateSince = 0;
    static int candidate = defaultMenuRotation, lastLandscape = defaultMenuRotation;
    const auto time = now();
    if (screen != Screen::Menu) {
        candidate = menuRotation;
        return;
    }
    if (time - lastSample < 40) return;
    lastSample = time;
    float x, y, z;
    const int rotation = M5.Imu.getAccel(&x, &y, &z)
        ? rotationForAcceleration(x, y, z, menuRotation, lastLandscape) : menuRotation;
    if (rotation != candidate) {
        candidate = rotation;
        candidateSince = time;
    } else if (time - candidateSince >= 120) {
        menuRotation = candidate;
        if (menuRotation & 1) lastLandscape = menuRotation;
    }
}
struct MenuFrame {
    int rotation;
    float tileScale = 1.0f;
};
MenuFrame menuFrame(int64_t time) {
    constexpr int flipDuration = 180;
    static int from = defaultMenuRotation, to = defaultMenuRotation;
    static int64_t startedAt = 0;
    if (screen != Screen::Menu) {
        from = to = menuRotation;
        return {menuRotation};
    }

    auto elapsed = time - startedAt;
    if (from == to || elapsed >= flipDuration) {
        from = to;
        if (from == menuRotation) return {from};
        to = menuRotation;
        startedAt = time;
        elapsed = 0;
    }
    const float progress = elapsed / float(flipDuration);
    const float scale = std::max(0.06f, std::abs(std::cos(progress * 3.14159265f)));
    return {elapsed < flipDuration / 2 ? from : to, scale};
}
float scrollOffset() {
    const auto remaining = 1.0f - std::clamp((now() - selectionAt) / float(scrollDuration), 0.0f, 1.0f);
    return scrollFrom * remaining * remaining;
}

int macTiles(std::array<uint8_t, 4>& actions) {
    int count = 0;
    for (int slot = 0; slot < int(macContent.apps.size()); ++slot)
        if (!macContent.apps[slot].empty()) actions[count++] = slot + 1;
    actions[count++] = 4;
    return count;
}

bool wakeMacDisplay() {
    if (!macDisplay.wake(now())) return false;
    M5.Display.wakeup();
    M5.Display.setBrightness(settings.brightness * 255 / 100);
    return true;
}

void dismissMacBanner() {
    macBannerUntil = 0;
    macContent.source.clear();
    macContent.title.clear();
}

void tickMacScreen() {
    if (macRemotePoll(macContent)) {
        if (screen == Screen::Mac) {
            wakeMacDisplay();
            macBannerUntil = now() + macBannerDuration;
        } else dismissMacBanner();
    } else if (macBannerUntil && now() >= macBannerUntil) dismissMacBanner();
    if (screen != Screen::Mac) return;
    std::array<uint8_t, 4> actions;
    macSelection = std::min(macSelection, macTiles(actions) - 1);
    const int code = mac_pairing_code();
    if (code >= 0 && code != macPin) wakeMacDisplay();
    macPin = code;
    const bool link = mac_ble_connected();
    if (link && !macLinkShown) wakeMacDisplay();
    macLinkShown = link;
    if (macDisplay.expire(now())) {
        M5.Display.waitDMA();
        M5.Display.sleep();
    }
}

std::string readSettings(nvs_handle_t store, bool legacy) {
    size_t length = 0;
    const auto key = legacy ? "settings" : "settings-v2";
    const auto get = [&](char* value) {
        return legacy ? nvs_get_str(store, key, value, &length) : nvs_get_blob(store, key, value, &length);
    };
    if (get(nullptr) != ESP_OK || length == 0 || length > 8192) return {};
    std::string value(length, '\0');
    if (get(value.data()) != ESP_OK || value.back() != '\0') return {};
    value.resize(length - 1);
    return value;
}

void loadSettings() {
    nvs_handle_t store;
    if (nvs_open("stickvoice", NVS_READONLY, &store) != ESP_OK) return;
    auto encoded = readSettings(store, false);
    if (encoded.empty()) encoded = readSettings(store, true);
    if (auto* config = cJSON_Parse(encoded.c_str())) {
        const auto read = [&](const char* key) {
            auto* value = cJSON_GetStringValue(cJSON_GetObjectItemCaseSensitive(config, key));
            return std::string(value ? value : "");
        };
        if (auto* profiles = cJSON_GetObjectItemCaseSensitive(config, "networks")) {
            decodeNetworks(profiles, {}, settings.networks);
        } else if (auto ssid = read("ssid"); !ssid.empty()) {
            settings.networks.push_back({std::move(ssid), read("password")});
        }
        if (auto* location = cJSON_GetObjectItemCaseSensitive(config, "location"))
            decodeLocation(location, settings.location);
        settings.openAIKey = read("openAIKey");
        settings.serverHost = read("serverHost");
        settings.serverCA = read("serverCA");
        settings.serverToken = read("serverToken");
        settings.diarynchyURL = read("diarynchyURL");
        if (validWebhook(settings.diarynchyURL)) settings.diarynchyToken = read("diarynchyToken");
        settings.host = read("host");
        if (auto* brightness = cJSON_GetObjectItemCaseSensitive(config, "brightness"); cJSON_IsNumber(brightness))
            settings.brightness = std::clamp(brightness->valueint, 10, 100);
        if (auto* volume = cJSON_GetObjectItemCaseSensitive(config, "volume"); cJSON_IsNumber(volume))
            settings.volume = std::clamp(volume->valueint, 0, maxVolume);
        if (auto* voice = cJSON_GetObjectItemCaseSensitive(config, "voiceVolume"); cJSON_IsNumber(voice))
            settings.voiceVolume = std::clamp(voice->valueint, 0, maxVolume);
        else if (!settings.volume) settings.voiceVolume = 0;
        settings.tones = !cJSON_IsFalse(cJSON_GetObjectItemCaseSensitive(config, "tones"));
        cJSON_Delete(config);
    }
    nvs_close(store);
}

void speakerOff() {
    cueEndsAt = 0;
    if (speakerEnabled) {
        M5.Speaker.stop();
        M5.Speaker.end();
        speakerEnabled = false;
    }
    free(voiceSample);
    voiceSample = nullptr;
    voicePlaying = false;
}
void applySpeakerVolume() {
    const int level = voicePlaying ? settings.voiceVolume : settings.volume;
    const auto output = speakerVolume(level, speakerVolumeLimit() == maxVolume);
    if (M5.Speaker.getVolume() != output) M5.Speaker.setVolume(output);
    speakerPowerCheckedAt = now();
}
void speakerOn() {
    if (speakerEnabled) return;
    speakerEnabled = M5.Speaker.begin();
    applySpeakerVolume();
    speakerAt = now();
}
void captureReady(void*, void* data, size_t) {
    auto* buffer = static_cast<int16_t*>(data);
    xQueueSend(micQueue, &buffer, 0);
}
void stopMic() {
    M5.Mic.end();
    if (micQueue) xQueueReset(micQueue);
}
bool startMic(size_t samples = micBlockSamples) {
    speakerOff();
    M5.Mic.setSampleRate(sampleRate);
    if (!micQueue || !M5.Mic.begin()) return false;
    level = peak = 0;
    micAt = now();
    M5.Mic.setBufferReleaseCallback(nullptr, captureReady);
    for (auto& buffer : micBuffers) {
        if (!M5.Mic.record(buffer.data(), samples, sampleRate, false)) {
            stopMic();
            return false;
        }
    }
    return true;
}
void menu() {
    speakerOff();
    networkRelease();
    change(Screen::Menu);
}
void showNotice(const char* title, const char* detail, bool error, int64_t length, bool landscape) {
    noticeLandscape = landscape;
    notice = title;
    noticeDetail = detail;
    noticeError = error;
    noticeLength = length;
    feedbackPlayed = false;
    if (settings.tones && settings.volume) speakerOn();
    change(Screen::Notice);
}
void showNotice(const char* title, const char* detail, bool error, int64_t length) {
    showNotice(title, detail, error, length, landscapeScreen());
}

void completeDiary(bool limit) {
    stopMic();
    if (!diary.finish()) {
        showNotice("Не сохранено", "Повторите запись", true, 2500);
        return;
    }
    if (limit && !diary.room()) showNotice("Память заполнена", "Подключите Mac", false, 2400);
    else if (limit) showNotice("Сохранено", "Лимит 10 минут", false, 2000);
    else showNotice("Сохранено", "", false, 1300);
}

void startDiary(RecordingKind kind = RecordingKind::Diary) {
    if (!storageReady) return showNotice("Память недоступна", "Проверьте прошивку", true, 0, false);
    if (!diary.room()) return showNotice("Память заполнена", "Подключите Mac", true, 0, false);
    networkPauseUpload();
    if (kind == RecordingKind::Todoist && !settings.serverHost.empty()) kind = RecordingKind::ServerTodoist;
    if (!diary.start(kind)) return showNotice("Ошибка записи", "Повторите попытку", true, 0, false);
    if (!startMic()) {
        diary.discard();
        return showNotice("Ошибка микрофона", "Повторите попытку", true, 0, false);
    }
    diaryFrames = 0;
    diaryWave.fill(0);
    waveHead = 0;
    wavePeak = 0;
    level = peak = 0;
    peakAt = 0;
    change(Screen::Record);
}

void startTiny() {
    if (!vad) return showNotice("Мало памяти", "Повторите попытку", true, 2400);
    if (!wav) wav = static_cast<uint8_t*>(heap_caps_malloc(44 + tinyMaxSamples * 2, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if (!wav) return showNotice("Мало памяти", "Повторите попытку", true, 2400);
    if (!networkStart()) return showNotice("TinyAI ещё занят", "Подождите немного", false, 2200);
    change(Screen::Connect);
}

void submit() {
    if (!voiceFrames || !totalSamples) return;
    stopMic();
    const auto start = std::max(0, firstSpeech - sampleRate / 4);
    const auto end = std::min(totalSamples, lastSpeech + sampleRate / 4);
    const auto bytes = size_t(end - start) * sizeof(int16_t);
    memmove(wav + 44, wav + 44 + start * sizeof(int16_t), bytes);
    writeWavHeader(wav, bytes);
    feedbackPlayed = false;
    replyStarted = false;
    speakerOn();
    networkQuestion(wav, 44 + bytes);
    change(Screen::Accepted);
}

void captureFailed() {
    const bool wasRecording = recording();
    stopMic();
    if (wasRecording) {
        if (diaryFrames && diary.finish()) {
            return showNotice("Сохранено частично", "Сбой микрофона", true, 0);
        }
        diary.discard();
    }
    showNotice("Ошибка микрофона", "Повторите попытку", true, wasRecording ? 0 : 2600);
}

void processFrame(const int16_t* capture) {
    float sum = 0, squares = 0;
    for (int i = 0; i < frameSamples; ++i) {
        const float x = capture[i] / 32768.0f;
        sum += x;
        squares += x * x;
    }
    const float average = sum / frameSamples;
    const float rms = std::sqrt(std::max(0.0f, squares / frameSamples - average * average));
    const float db = 20.0f * std::log10(std::max(0.0001f, rms));
    const float display = recording() ? diaryDisplayLevel(db)
                                      : std::clamp((db + 56.0f) / 51.0f, 0.0f, 1.0f);
    level = std::max(display, level * 0.902f);
    if (level >= peak || now() - peakAt > 180) {
        peak = level >= peak ? level : std::max(level, peak - 0.035f);
        if (level >= peak) peakAt = now();
    }
    if (recording()) {
        if (!diary.append(capture)) {
            stopMic();
            diary.discard();
            showNotice("Ошибка памяти", "Подключите Mac", true, 0);
            return;
        }
        ++diaryFrames;
        wavePeak = std::max(wavePeak, display);
        if (diaryFrames % 3 == 0) {
            diaryWave[waveHead] = uint8_t(std::round(wavePeak * 255));
            waveHead = (waveHead + 1) % waveRows;
            wavePeak = 0;
        }
        if (diaryFrames >= diaryMaxFrames || (diaryFrames % 20 == 0 && !diary.room())) completeDiary(true);
        return;
    }
    memcpy(wav + 44 + totalSamples * 2, capture, frameBytes);
    totalSamples += frameSamples;
    if (fvad_process(vad, capture, frameSamples) == 1) {
        if (firstSpeech < 0) firstSpeech = totalSamples - frameSamples;
        ++voiceFrames;
        lastSpeech = totalSamples;
    }
    if (voiceFrames > 500 && totalSamples - lastSpeech >= 3 * sampleRate) {
        submit();
    } else if (totalSamples >= tinyMaxSamples) {
        stopMic();
        if (voiceFrames) change(Screen::SendPrompt);
        else showNotice("Речь не слышна", "Попробуйте ещё", true, 2100);
    }
}

void finishIntercom(bool micError);

void processMic() {
    const bool live = intercomState == IntercomState::Sending;
    if (!recording() && !listening() && !live) return;
    int16_t* buffer = nullptr;
    if (xQueueReceive(micQueue, &buffer, 0) != pdTRUE) {
        if (live) {
            if (now() - micAt > 500) finishIntercom(true);
        } else if (now() - micAt > 2000) captureFailed();
        return;
    }
    micAt = now();
    const size_t samples = live ? intercomSamples : micBlockSamples;
    MicBlock block;
    memcpy(block.data(), buffer, samples * sizeof(*buffer));
    // Give the microphone another block before encoding or updating the display.
    const bool queued = M5.Mic.record(buffer, samples, sampleRate, false);
    if (live) {
        std::array<uint8_t, MAC_INTERCOM_OPUS_BYTES> packet;
        const int length = opus_encode(intercomEncoder.get(), block.data(), samples, packet.data(), packet.size());
        if (length > 0) mac_ble_intercom_send(intercomSession, intercomSequence++, packet.data(), length);
        if (!queued || length < 0) finishIntercom(true);
        return;
    }
    for (size_t offset = 0; offset < block.size() && (recording() || listening()); offset += frameSamples) {
        processFrame(block.data() + offset);
    }
    if (!queued && (recording() || listening())) captureFailed();
}

void networkNotice() {
    const std::string message = networkMessage();
    if (message == "configure") showNotice("Настройте TinyAI", "Подключите Mac", true, 0);
    else if (message == "wifi_connect") showNotice("Нет Wi-Fi", "Проверьте сеть", true, 0);
    else if (message == "server") showNotice("Ошибка сервера", "Проверьте на Mac", true, 0);
    else if (message == "clock") showNotice("Часы не настроены", "Подключите Mac", true, 0);
    else if (message == "token") showNotice("Нет доступа", "Ключ и разрешения", true, 0);
    else if (message == "model") showNotice("Модель недоступна", "Подробности на Mac", true, 0);
    else if (message == "not_found") showNotice("OpenAI · 404", "Подробности на Mac", true, 0);
    else if (message == "empty") showNotice("Речь не слышна", "Попробуйте ещё", true, 0);
    else if (message == "quota") showNotice("Квота OpenAI", "Проверьте проект", true, 0);
    else if (message == "rate") showNotice("Лимит OpenAI", "Попробуйте позже", true, 0);
    else if (strcmp(networkStage(), "transcription") == 0) showNotice("Ошибка распознавания", "Подробности на Mac", true, 0);
    else if (strcmp(networkStage(), "realtime") == 0) showNotice("Ошибка ответа", "Подробности на Mac", true, 0);
    else showNotice("Ошибка соединения", "Подробности на Mac", true, 0);
}

void fillCueTone(int16_t* samples, int length, int frequency, int amplitude) {
    for (int i = 0; i < length; ++i) {
        const float envelope = std::min({1.0f, i / 110.0f, (length - i - 1) / 160.0f});
        samples[i] = int16_t(std::sin(6.2831853f * frequency * i / cueRate) * amplitude * envelope);
    }
}

void playMenuCue() {
    if (!settings.tones || !settings.volume) return;

    constexpr int lengthMs = 55;
    constexpr int lead = cueRate * cueLeadMs / 1000;
    constexpr int length = cueRate * lengthMs / 1000;
    static const auto samples = [] {
        std::array<int16_t, lead + length> audio{};
        fillCueTone(audio.data() + lead, length, 1760, 18000);
        return audio;
    }();

    speakerOn();
    // Replace a pending beep during fast navigation so playback never stalls the buttons.
    if (speakerEnabled && M5.Speaker.playRaw(samples.data(), samples.size(), cueRate, false, 1, 0, true)) {
        cueEndsAt = now() + cueLeadMs + lengthMs + cueDrainMs;
    }
}

bool playCue(const std::array<int, 2>& frequencies) {
    if (!speakerEnabled || !settings.tones || !settings.volume) return false;

    // A silent lead-in starts the I2S clock before the first audible samples.
    static std::array<int16_t, cueRate * cueLengthMs / 1000> samples{};
    samples.fill(0);
    const int lead = cueRate * cueLeadMs / 1000;
    const int segmentLength = cueRate * 100 / 1000;
    const int gap = cueRate * 28 / 1000;
    for (size_t segment = 0; segment < frequencies.size(); ++segment) {
        const int offset = lead + int(segment) * (segmentLength + gap);
        fillCueTone(samples.data() + offset, segmentLength, frequencies[segment], 21000);
    }
    if (!M5.Speaker.playRaw(samples.data(), samples.size(), cueRate, false, 1, 0)) return false;
    cueEndsAt = now() + cueLengthMs + cueDrainMs;
    return true;
}

bool playCue(bool success, bool accepted) {
    if (accepted) return playCue({1760, 2200});
    return success ? playCue({1470, 2200}) : playCue({1200, 850});
}

bool cuePlaying() {
    return now() < cueEndsAt || M5.Speaker.isPlaying();
}

bool playIntercomCue(bool starting) {
    if (!settings.volume) return false;
    constexpr int lead = cueRate * cueLeadMs / 1000;
    constexpr int note = cueRate * 34 / 1000;
    constexpr int gap = cueRate * 14 / 1000;
    constexpr int duration = cueLeadMs + 2 * 34 + 14;
    static const auto tones = [] {
        std::array<std::array<int16_t, lead + 2 * note + gap>, 2> audio{};
        fillCueTone(audio[0].data() + lead, note, 950, 21000);
        fillCueTone(audio[0].data() + lead + note + gap, note, 1500, 21000);
        fillCueTone(audio[1].data() + lead, note, 1400, 21000);
        fillCueTone(audio[1].data() + lead + note + gap, note, 780, 21000);
        return audio;
    }();
    speakerOff();
    speakerOn();
    const auto& audio = tones[starting ? 0 : 1];
    if (!speakerEnabled || !M5.Speaker.playRaw(audio.data(), audio.size(), cueRate, false, 1, 0)) {
        speakerOff();
        return false;
    }
    cueEndsAt = now() + duration;
    return true;
}

void finishIntercom(bool micError) {
    mac_ble_intercom_send(intercomSession, intercomSequence, nullptr, 0);
    if (intercomState == IntercomState::Sending) stopMic();
    intercomEncoder.reset();
    intercomMicError = micError;
    intercomHoldBlocked = M5.BtnA.isPressed();
    intercomState = playIntercomCue(false) ? IntercomState::Ending : IntercomState::Ready;
}

bool startIntercomCapture() {
    int error = OPUS_OK;
    intercomEncoder.reset(opus_encoder_create(sampleRate, 1, OPUS_APPLICATION_VOIP, &error));
    if (error != OPUS_OK || !intercomEncoder ||
        opus_encoder_ctl(intercomEncoder.get(), OPUS_SET_BITRATE(mac_ble_intercom_bitrate())) != OPUS_OK ||
        opus_encoder_ctl(intercomEncoder.get(), OPUS_SET_VBR(0)) != OPUS_OK ||
        opus_encoder_ctl(intercomEncoder.get(), OPUS_SET_COMPLEXITY(1)) != OPUS_OK ||
        !startMic(intercomSamples)) return false;
    return true;
}

void intercomButtons() {
    if (!M5.BtnA.isPressed()) intercomHoldBlocked = false;
    const bool held = M5.BtnA.isPressed();
    const bool linked = mac_ble_intercom_ready();
    switch (intercomState) {
        case IntercomState::Ready:
            if (M5.BtnB.wasPressed()) {
                menu();
            } else if (linked && !intercomHoldBlocked && M5.BtnA.pressedFor(120)) {
                intercomMicError = false;
                if (!++intercomSession) ++intercomSession;
                intercomSequence = 0;
                mac_ble_intercom_start(intercomSession);
                playIntercomCue(true);
                intercomState = IntercomState::Starting;
            }
            break;
        case IntercomState::Starting:
            if (!held || !linked) finishIntercom(false);
            else if (!cuePlaying()) {
                if (startIntercomCapture()) intercomState = IntercomState::Sending;
                else finishIntercom(true);
            }
            break;
        case IntercomState::Sending:
            if (!held || !linked) finishIntercom(false);
            break;
        case IntercomState::Ending:
            if (!cuePlaying()) {
                speakerOff();
                intercomState = IntercomState::Ready;
            }
            break;
    }
}

void timerCue(bool rising) {
    if (!settings.tones || !settings.volume) return;
    speakerOff();
    speakerOn();
    if (rising) playCue({1318, 1976});
    else playCue({1976, 1318});
}

void newUSBEventID(char (&id)[17]) {
    const auto first = esp_random(), second = esp_random();
    snprintf(id, sizeof(id), "%08x%08x", unsigned(first), unsigned(second));
}

void cherryTransition() {
    const bool focus = cherry.phase() == CherryTimer::Phase::Focus;
    if (focus) newUSBEventID(cherryFocus);
    timerCue(focus);
}

void tickState() {
    const auto status = networkState();
    const auto elapsed = now() - opened;
    if (speakerEnabled && (timerScreen() || screen == Screen::Menu || screen == Screen::Info || screen == Screen::BtShoot ||
        screen == Screen::Connect || screen == Screen::SOS || screen == Screen::Mac) &&
        (!settings.tones || !settings.volume || !cuePlaying())) speakerOff();
    if (speakerEnabled && now() - speakerPowerCheckedAt >= 100) applySpeakerVolume();
    if (screen == Screen::Timer && countdown.expire(now())) {
        timerState = TimerState::Done;
        timerCue(false);
    }
    if (screen == Screen::Cherry && cherry.advance(now())) cherryTransition();
    if (screen == Screen::SOS && !usbPairedConnected()) sosRequest[0] = '\0';
    if (screen == Screen::Connect) {
        if (status == NetworkState::Ready) {
            if (!startMic()) return showNotice("Ошибка микрофона", "Повторите попытку", true, 2400);
            voiceFrames = totalSamples = 0;
            firstSpeech = -1;
            lastSpeech = 0;
            fvad_reset(vad);
            fvad_set_sample_rate(vad, sampleRate);
            fvad_set_mode(vad, 2);
            quietStarted = now();
            change(Screen::Listen);
        } else if (status == NetworkState::Error || status == NetworkState::Cancelled) networkNotice();
    }
    if (screen == Screen::Listen && !voiceFrames && now() - quietStarted >= 30000) {
        stopMic();
        showNotice("Речь не слышна", "Попробуйте ещё", true, 2200);
    }
    if (screen == Screen::Accepted && elapsed >= speakerWarmupMs) {
        playCue(true, true);
        change(Screen::Processing);
    }
    if (screen == Screen::Processing && !cuePlaying()) {
        if (status == NetworkState::Error || status == NetworkState::Cancelled) networkNotice();
        else if (status == NetworkState::Reply) {
            if (!settings.voiceVolume) {
                networkCancel();
                return menu();
            }
            voicePlaying = true;
            applySpeakerVolume();
            replyPCM = networkAudio(replySamples);
            replyQueued = networkStreamingReply() ? std::min(replySamples, size_t(4800)) : replySamples;
            if (!speakerEnabled || !replyPCM || !replyQueued ||
                !M5.Speaker.playRaw(replyPCM, replyQueued, 24000, false, 1, 0)) {
                networkCancel();
                voicePlaying = false;
                applySpeakerVolume();
                return showNotice("Ошибка динамика", "Повторите попытку", true, 2400);
            }
            replyStarted = false;
            change(Screen::Reply);
        }
    }
    if (screen == Screen::Reply) {
        if (networkStreamingReply()) {
            if (status == NetworkState::Error || status == NetworkState::Cancelled) {
                speakerOff();
                networkNotice();
                return;
            }
            networkAudio(replySamples);
            const auto available = replySamples - replyQueued;
            if (M5.Speaker.isPlaying(0) < 2 && (available >= 4800 || (available && !networkBusy()))) {
                const auto count = std::min(available, size_t(4800));
                if (M5.Speaker.playRaw(replyPCM + replyQueued, count, 24000, false, 1, 0)) replyQueued += count;
            }
        }
        if (M5.Speaker.isPlaying()) replyStarted = true;
        else if (replyQueued == replySamples && !networkBusy() && (replyStarted || elapsed > 350)) {
            menu();
            return;
        }
        const size_t offset = std::min(replySamples, size_t(std::max<int64_t>(0, elapsed) * 24));
        float sum = 0;
        const size_t end = std::min(replySamples, offset + 480);
        for (size_t i = offset; i < end; ++i) sum += std::abs(int(replyPCM[i])) / 32768.0f;
        level = std::max(level * 0.86f, std::min(1.0f, sum / 65.0f));
    }
    if (screen == Screen::Notice) {
        if (!feedbackPlayed && elapsed >= speakerWarmupMs && now() - speakerAt >= speakerWarmupMs) {
            bool queued;
            if (speakerTest == SpeakerTest::Pending && testVoice) {
                const size_t bytes = voiceTestEnd - voiceTestStart;
                const size_t samples = bytes / sizeof(int16_t);
                queued = false;
                if (speakerEnabled && voiceSample) {
                    voicePlaying = true;
                    applySpeakerVolume();
                    queued = M5.Speaker.playRaw(voiceSample, samples, 24000, false, 1, 0);
                    if (queued) cueEndsAt = now() + (1000 * samples / 24000) + 70;
                }
            } else queued = playCue(!noticeError, false);
            if (speakerTest == SpeakerTest::Pending) {
                speakerTest = queued ? SpeakerTest::Playing : SpeakerTest::Failed;
            }
            feedbackPlayed = true;
        }
        if (speakerTest == SpeakerTest::Playing && !cuePlaying()) speakerTest = SpeakerTest::Done;
        if (noticeLength > 0 && elapsed >= noticeLength && !cuePlaying()) menu();
    }
}

void timerButtons() {
    if (M5.BtnB.pressedFor(650)) return menu();
    if (M5.BtnB.wasReleased()) {
        if (timerState == TimerState::Ready) timerMinutes = timerMinutes % 99 + 1;
        countdown.reset(timerMinutes * 60);
        timerState = TimerState::Ready;
    } else if (M5.BtnA.wasPressed()) {
        const auto time = now();
        if (timerState == TimerState::Running) {
            if (countdown.pause(time)) timerState = TimerState::Paused;
        } else {
            if (timerState != TimerState::Paused) countdown.reset(timerMinutes * 60);
            countdown.start(time);
            timerState = TimerState::Running;
            timerCue(true);
        }
    }
}

void projectorButtons() {
    if (projectorIgnoreRelease) {
        if (!M5.BtnA.isPressed() && !M5.BtnB.isPressed()) projectorIgnoreRelease = false;
        return;
    }
    constexpr unsigned holdMs = 650;
    if (M5.BtnB.wasReleaseFor(holdMs)) {
        scrollFrom = 0;
        menu();
    } else if (M5.BtnB.wasReleased()) {
        scrollFrom = std::min(scrollOffset() + 1.0f, 2.0f);
        projectorSelection = (projectorSelection + 1) % std::size(projectorTiles);
        selectionAt = now();
        projectorSendError = false;
    } else if (M5.BtnA.wasReleased() && !M5.BtnB.isPressed()) {
        projectorSendError = !projector::send(projectorTiles[projectorSelection].command);
    }
}

void buttons() {
    if (screen == Screen::Intercom) return intercomButtons();
    if (screen == Screen::Mac) {
        const bool a = M5.BtnA.wasPressed(), b = M5.BtnB.wasPressed();
        if ((!a && !b) || wakeMacDisplay() || macPin >= 0) return;
        const bool banner = macBannerUntil > now();
        if (banner) dismissMacBanner();
        std::array<uint8_t, 4> actions;
        const int count = macTiles(actions);
        if (b) {
            if (count > 1) {
                scrollFrom = std::min(scrollOffset() + 1.0f, 2.0f);
                macSelection = (macSelection + 1) % count;
                selectionAt = now();
            }
        } else if (!banner) {
            mac_ble_action(actions[macSelection]);
        }
        return;
    }
    if (screen == Screen::Projector) return projectorButtons();
    if (screen == Screen::Info && M5.BtnA.wasReleaseFor(1000)) {
        if (shutter_paired()) shutter_forget();
    } else if (screen == Screen::Info && M5.BtnA.wasReleased() && mac_ble_paired()) {
        change(Screen::MacReset);
        return;
    }
    if (screen == Screen::Timer) return timerButtons();
    const bool a = M5.BtnA.wasPressed(), b = M5.BtnB.wasPressed();
    if (!a && !b) return;
    if (screen == Screen::Menu) {
        if (usbPairPending()) { usbPairDecision(a); return; }
        if (b) {
            scrollFrom = std::min(scrollOffset() + 1.0f, 2.0f);
            selection = static_cast<Mode>((int(selection) + 1) % int(Mode::Count));
            selectionAt = now();
            playMenuCue();
        } else if (selection == Mode::TinyAI) startTiny();
        else if (selection == Mode::Info) change(Screen::Info);
        else if (selection == Mode::Timer) {
            countdown.reset(timerMinutes * 60);
            timerState = TimerState::Ready;
            change(Screen::Timer);
        } else if (selection == Mode::Cherry) {
            cherry.reset();
            change(Screen::Cherry);
        } else if (selection == Mode::SOS) {
            sosRequest[0] = '\0';
            if (usbPairedConnected()) newUSBEventID(sosRequest);
            change(Screen::SOS);
        } else if (selection == Mode::Mac) {
            scrollFrom = 0;
            macSelection = 0;
            wakeMacDisplay();
            change(Screen::Mac);
        } else if (selection == Mode::Intercom) {
            speakerOff();
            intercomState = IntercomState::Ready;
            intercomHoldBlocked = intercomMicError = false;
            change(Screen::Intercom);
        } else if (selection == Mode::Projector) {
            speakerOff();
            scrollFrom = 0;
            projectorSelection = 0;
            projectorSendError = false;
            projectorIgnoreRelease = true;
            change(Screen::Projector);
        } else if (selection == Mode::BtShoot) {
            btshoot_enter(M5.Power.getBatteryLevel());
            change(Screen::BtShoot);
        } else if (selection == Mode::Diarynchy) startDiary(RecordingKind::Diarynchy);
        else startDiary(selection == Mode::Todoist ? RecordingKind::Todoist : RecordingKind::Diary);
    } else if (screen == Screen::MacReset) {
        if (a && !b) mac_ble_forget();
        change(Screen::Info);
    } else if (screen == Screen::Cherry) {
        if (b) {
            cherry.reset();
            menu();
        } else if (cherry.phase() == CherryTimer::Phase::Ready) {
            newUSBEventID(cherrySession);
            cherry.start(now());
            cherryTransition();
        }
    } else if (screen == Screen::Info || screen == Screen::SOS) {
        if (b) menu();
    } else if (screen == Screen::BtShoot) {
        if (b) {
            menu();
        } else if (a) btshoot_press();
    } else if (screen == Screen::Record) {
        if (b) change(Screen::Discard);
        else if (diaryFrames) completeDiary(false);
    } else if (screen == Screen::Discard) {
        if (b) {
            stopMic();
            diary.discard();
            menu();
        } else change(Screen::Record);
    } else if (screen == Screen::Notice) {
        if (speakerTest == SpeakerTest::Pending || speakerTest == SpeakerTest::Playing) return;
        if ((!settings.tones || !settings.volume || feedbackPlayed) && !cuePlaying()) menu();
    } else if (b || (a && screen == Screen::Reply)) {
        if (listening()) stopMic();
        networkCancel();
        menu();
    } else if (a && (screen == Screen::Listen || screen == Screen::SendPrompt) && voiceFrames >= 5) {
        submit();
    }
}

void centered(const char* text, int y, uint32_t color = ink) {
    constexpr int margin = 8;
    const int screenWidth = canvas.width();
    const int maxWidth = screenWidth - 2 * margin;
    canvas.setTextColor(color);
    canvas.setFont(&displayFont::body);
    if (canvas.textWidth(text) > maxWidth) canvas.setFont(&displayFont::compact);
    const auto drawLine = [&](const char* line, int row) {
        canvas.drawString(line, std::max<int>(margin, (screenWidth - canvas.textWidth(line)) / 2), row);
    };
    canvas.setClipRect(margin, y, maxWidth, 36);
    if (canvas.textWidth(text) <= maxWidth) {
        drawLine(text, y);
    } else {
        const std::string full(text);
        auto split = full.rfind(' ');
        while (split != std::string::npos && canvas.textWidth(full.substr(0, split).c_str()) > maxWidth) {
            if (split == 0) { split = std::string::npos; break; }
            split = full.rfind(' ', split - 1);
        }
        if (split == std::string::npos) drawLine(text, y);
        else {
            drawLine(full.substr(0, split).c_str(), y);
            drawLine(full.substr(split + 1).c_str(), y + 17);
        }
    }
    canvas.clearClipRect();
}

struct PowerStatus {
    int battery = -1;
    bool charging = false;
};

PowerStatus powerStatus() {
    static PowerStatus status;
    static int64_t readAt = -1000;
    if (now() - readAt >= 1000) {
        status.battery = std::min<int>(100, M5.Power.getBatteryLevel());
        status.charging = M5.Power.isCharging() == m5::Power_Class::is_charging_t::is_charging;
        readAt = now();
    }
    return status;
}

void batteryIcon(int x, int y, PowerStatus power) {
    canvas.drawRoundRect(x, y + 3, 13, 8, 2, muted);
    canvas.fillRect(x + 13, y + 5, 2, 4, muted);
    if (power.charging) {
        canvas.drawLine(x + 8, y, x + 4, y + 7, mint);
        canvas.drawFastHLine(x + 4, y + 7, 6, mint);
        canvas.drawLine(x + 9, y + 7, x + 5, y + 13, mint);
    } else if (power.battery > 0) {
        canvas.fillRect(x + 2, y + 5, std::max(1, power.battery * 9 / 100), 4,
                        power.battery < 15 ? coral : mint);
    }
}

void header() {
    constexpr uint32_t green = 0x58e483;
    const auto power = powerStatus();
    const int edge = canvas.width() - 6;
    canvas.fillRect(0, 0, canvas.width(), canvas.width() > canvas.height() ? 20 : 24, background);
    canvas.setFont(&displayFont::compact);
    canvas.setTextColor(ink);
    const bool usb = usbConnected();
    const bool wifi = networkWiFiConnected();
    const bool bluetooth = mac_ble_connected() || btshoot_status() == BTSHOOT_READY;
    if (usb) {
        canvas.drawFastVLine(11, 5, 13, mint);
        canvas.drawFastHLine(8, 9, 7, mint);
        canvas.drawFastHLine(8, 14, 7, mint);
        canvas.drawString("USB", 21, 5);
    } else if (wifi) {
        canvas.fillArc(12, 15, 8, 7, 225, 315, mint);
        canvas.fillArc(12, 15, 5, 4, 225, 315, mint);
        canvas.fillCircle(12, 15, 1, mint);
        canvas.drawString("Wi-Fi", 24, 5);
        if (networkOpenAIAvailable() && canvas.width() > 180) canvas.fillCircle(61, 12, 3, green);
    }

    char percentage[16];
    if (power.battery < 0) snprintf(percentage, sizeof(percentage), "--%%");
    else snprintf(percentage, sizeof(percentage), "%d%%", power.battery);
    const int percentX = edge - 20 - canvas.textWidth(percentage);
    {
        const bool error = !strcmp(mac_ble_status(), "error");
        const auto color = bluetooth ? mint : error ? coral : muted;
        const int x = percentX - 33;
        const int center = x + 4;
        canvas.drawFastVLine(center, 4, 13, color);
        canvas.drawLine(center, 4, x + 8, 7, color);
        canvas.drawLine(x + 8, 7, x, 13, color);
        canvas.drawLine(x, 7, x + 8, 13, color);
        canvas.drawLine(x + 8, 13, center, 16, color);
        canvas.setTextColor(color);
        canvas.drawString("BT", x + 12, 5);
    }
    canvas.setTextColor(power.battery >= 0 && power.battery < 15 ? coral : ink);
    canvas.drawString(percentage, percentX, 5);
    batteryIcon(edge - 15, 5, power);
}

struct Tile {
    const char* title;
    uint32_t accent;
    uint32_t shade;
};
constexpr std::array<Tile, int(Mode::Count)> tiles{{
    {"Diary", 0x81e9bd, 0x153c38},
    {"Diarynchy", 0x9ccccf, 0x284446},
    {"TinyAI", tinyAccent, 0x33284f},
    {"Todoist", 0xff9b8f, 0x4a2936},
    {"BTShoot", 0xffca75, 0x493720},
    {"Info", 0x8fc5ff, 0x233b5c},
    {"Timer", 0x91ddff, 0x1c3b50},
    {"Cherry", cherryAccent, 0x4f2439},
    {"SOS", coral, 0x4a2936},
    {"Mac", 0xabcbff, 0x243b60},
    {"Intercom", 0xffd487, 0x45361f},
    {"Проектор", 0xc4baff, 0x352b57},
}};

void modeIcon(M5Canvas& target, Mode mode, int x, int y, uint32_t color) {
    switch (mode) {
        case Mode::Diary:
        case Mode::Diarynchy:
            for (int i = -2; i <= 2; ++i) {
                const int h = 5 + (2 - std::abs(i)) * 4;
                target.fillRoundRect(x + i * 6 - 1, y - h, 3, h * 2, 1, color);
            }
            break;
        case Mode::TinyAI:
            target.drawCircle(x, y, 13, color);
            target.drawCircle(x, y, 8, color);
            target.fillCircle(x, y, 3, color);
            target.fillCircle(x + 9, y - 10, 3, color);
            break;
        case Mode::Todoist:
            target.drawRoundRect(x - 12, y - 12, 24, 24, 5, color);
            target.drawLine(x - 7, y, x - 2, y + 5, color);
            target.drawLine(x - 2, y + 5, x + 7, y - 6, color);
            break;
        case Mode::BtShoot:
            target.drawRoundRect(x - 15, y - 8, 30, 21, 4, color);
            target.fillRoundRect(x - 7, y - 13, 13, 5, 2, color);
            target.drawCircle(x, y + 2, 6, color);
            break;
        case Mode::Info:
            target.drawRoundRect(x - 12, y - 12, 24, 24, 5, color);
            for (int i = 0; i < 3; ++i)
                target.fillRect(x - 6 + 5 * i, y + 6 - (5 + 3 * i), 2, 5 + 3 * i, color);
            break;
        case Mode::Timer:
            target.drawCircle(x, y, 12, color);
            target.drawFastHLine(x - 4, y - 16, 9, color);
            target.drawFastVLine(x, y - 8, 10, color);
            target.drawLine(x, y + 1, x + 5, y + 4, color);
            break;
        case Mode::Cherry:
            target.drawLine(x - 7, y + 2, x + 2, y - 13, color);
            target.drawLine(x + 7, y + 4, x + 2, y - 13, color);
            target.fillEllipse(x + 7, y - 11, 5, 2, color);
            target.fillCircle(x - 7, y + 6, 6, color);
            target.fillCircle(x + 7, y + 9, 6, color);
            break;
        case Mode::SOS:
            target.drawCircle(x, y, 13, color);
            target.fillRoundRect(x - 1, y - 8, 3, 10, 1, color);
            target.fillCircle(x, y + 6, 1, color);
            break;
        case Mode::Mac:
            target.drawRoundRect(x - 15, y - 10, 30, 19, 3, color);
            target.drawFastVLine(x, y + 9, 6, color);
            target.drawFastHLine(x - 7, y + 15, 15, color);
            break;
        case Mode::Intercom:
            target.fillRoundRect(x - 5, y - 14, 11, 20, 5, color);
            target.drawRoundRect(x - 9, y - 4, 19, 14, 6, color);
            target.drawFastVLine(x, y + 9, 6, color);
            target.drawFastHLine(x - 6, y + 15, 13, color);
            break;
        case Mode::Projector:
            target.drawRoundRect(x - 15, y - 9, 31, 18, 4, color);
            target.drawCircle(x + 7, y, 5, color);
            target.drawCircle(x + 7, y, 2, color);
            target.drawFastHLine(x - 10, y - 3, 8, color);
            target.drawFastHLine(x - 10, y, 8, color);
            target.drawFastHLine(x - 10, y + 3, 8, color);
            target.drawFastVLine(x - 10, y + 9, 3, color);
            target.drawFastVLine(x + 10, y + 9, 3, color);
            break;
        case Mode::Count: break;
    }
}

void buttonHint(int x, int y, const char* key, const char* action, uint32_t accent = muted) {
    canvas.fillRoundRect(x, y, 17, 16, 4, card);
    canvas.setFont(&displayFont::compact);
    canvas.setTextColor(accent);
    canvas.drawString(key, x + (17 - canvas.textWidth(key)) / 2, y + 1);
    canvas.setTextColor(muted);
    canvas.drawString(action, x + 22, y + 1);
}

void intercomDraw() {
    const bool sending = intercomState == IntercomState::Sending;
    const bool connected = mac_ble_intercom_ready();
    const auto accent = sending ? coral : connected ? mint : muted;
    canvas.fillRoundRect(9, 24, canvas.width() - 18, 80, 10, card);
    modeIcon(canvas, Mode::Intercom, canvas.width() / 2, 47, accent);
    const char* title = sending ? "Передача" : intercomState == IntercomState::Starting ? "Подготовка…" :
        intercomState == IntercomState::Ending ? "Передача завершена" : intercomMicError ? "Ошибка передачи" :
        connected ? "Intercom" : "Ожидание Mac";
    centered(title, 68, accent);
    if (!connected) centered(mac_ble_connected() ? "Обновите StickS3 Voice" : "StickS3 Voice · Bluetooth", 86, muted);
    buttonHint(9, 114, "A", sending ? "Отпустить" : "Удерживать", mint);
    buttonHint(153, 114, "B", "В меню");
}

void timerDraw() {
    const bool pomodoro = screen == Screen::Cherry;
    const auto phase = cherry.phase();
    const bool ready = phase == CherryTimer::Phase::Ready;
    const bool focus = phase == CherryTimer::Phase::Focus;
    const uint32_t accent = pomodoro && phase != CherryTimer::Phase::Break ? cherryAccent : mint;
    const int seconds = pomodoro ? cherry.remaining(now()) : countdown.remaining(now());
    char clock[8];
    snprintf(clock, sizeof(clock), "%02u:%02u", unsigned(seconds / 60), unsigned(seconds % 60));

    canvas.setFont(&displayFont::body);
    canvas.setTextColor(accent);
    canvas.drawString(pomodoro ? "Cherry" : "Timer", 12, 23);
    const char* stage = "";
    if (pomodoro) stage = ready ? "25 / 5 мин" : focus ? "Фокус" : "Отдых";
    else if (timerState == TimerState::Paused) stage = "Пауза";
    else if (timerState == TimerState::Done) stage = "Время вышло";
    canvas.setTextColor(muted);
    canvas.drawString(stage, canvas.width() - 12 - canvas.textWidth(stage), 23);

    canvas.setFont(&fonts::Font7);
    canvas.setTextColor(accent);
    canvas.drawString(clock, (canvas.width() - canvas.textWidth(clock)) / 2, 45);
    if (pomodoro) {
        if (ready) buttonHint(12, 111, "A", "Старт", accent);
        buttonHint(132, 111, "B", "Назад");
    } else {
        const char* action = "Старт";
        if (timerState == TimerState::Running) action = "Пауза";
        if (timerState == TimerState::Paused) action = "Дальше";
        buttonHint(12, 111, "A", action, accent);
        buttonHint(88, 111, "B", timerState == TimerState::Ready ? "+1 мин" : "Сброс");
        canvas.setTextColor(muted);
        const char* back = "Держать B · Назад";
        canvas.drawString(back, canvas.width() - 8 - canvas.textWidth(back), 94);
    }
}

void menuTile(M5Canvas& target, Mode mode, bool selected, int x, int y, int size) {
    const auto& tile = tiles[int(mode)];
    const auto mark = selected ? background : tile.accent;
    const int center = x + size / 2;
    target.fillRoundRect(x, y, size, size, 10, selected ? tile.accent : tile.shade);
    if (selected) target.drawRoundRect(x, y, size, size, 10, ink);
    modeIcon(target, mode, center, y + size / 2 - 14, mark);
    if ((mode == Mode::Diary && usbTransferActive()) ||
        (mode == Mode::Diarynchy && usbTransferActive(RecordingKind::Diarynchy)) ||
        (mode == Mode::Todoist && usbTransferActive(RecordingKind::Todoist))) {
        target.fillCircle(x + size - 8, y + 8, 2 + (now() / 180) % 2, mark);
    }
    target.setFont(&displayFont::compact);
    target.setTextColor(selected ? background : ink);
    target.drawString(tile.title, center - target.textWidth(tile.title) / 2, y + size / 2 + 10);
}

template<class Paint, class Accent>
void carouselDraw(bool landscape, float tileScale, int count, int index, Paint paint, Accent accent, bool showDots = true) {
    static M5Canvas tileSprite(&canvas);
    constexpr uint32_t transparent = 0xff00ff;
    constexpr int tileStep = tileSize + 6;
    const int offset = int(std::round(scrollOffset() * tileStep));
    const bool flip = tileScale < 1.0f &&
        (tileSprite.getBuffer() || tileSprite.createSprite(tileSize, tileSize));
    if (flip) tileSprite.setPivot(tileSize / 2, tileSize / 2);
    const int centerX = canvas.width() / 2;
    const int dotsY = canvas.height() - 8;
    const int clipTop = landscape ? 22 : 30;
    const int clipBottom = dotsY - 8;
    const int centerY = (clipTop + clipBottom) / 2;
    const int clipRight = canvas.width() - 4;
    canvas.setClipRect(4, clipTop, clipRight - 4, clipBottom - clipTop);
    for (int i = -3; i <= 2; ++i) {
        if (count == 1 && i != 0) continue;
        const int position = i * tileStep + offset;
        const bool selected = i == 0;
        const int tileCenterX = centerX + (landscape ? position : 0);
        const int x = tileCenterX - tileSize / 2;
        const int y = centerY + (landscape ? 0 : position) - tileSize / 2;
        if (x + tileSize <= 4 || x >= clipRight ||
            y + tileSize <= clipTop || y >= clipBottom) continue;
        const int item = (index + i + 2 * count) % count;
        if (flip) {
            tileSprite.fillScreen(transparent);
            paint(tileSprite, item, selected, 0, 0);
            tileSprite.pushRotateZoom(&canvas, tileCenterX, y + tileSize / 2, 0,
                                      landscape ? tileScale : 1.0f, landscape ? 1.0f : tileScale,
                                      transparent);
        } else {
            paint(canvas, item, selected, x, y);
        }
    }
    canvas.clearClipRect();
    if (!showDots) return;
    for (int i = 0; i < count; ++i) {
        const bool selected = i == index;
        canvas.fillCircle(centerX + (i - count / 2) * 9, dotsY,
                          selected ? 3 : 2, selected ? accent(i) : dim);
    }
}

void menuDraw(bool landscape, float tileScale) {
    carouselDraw(landscape, tileScale, int(Mode::Count), int(selection),
        [](M5Canvas& target, int index, bool selected, int x, int y) {
            menuTile(target, static_cast<Mode>(index), selected, x, y, tileSize);
        }, [](int index) { return tiles[index].accent; });
}

void projectorDraw() {
    const auto accent = tiles[int(Mode::Projector)].accent;
    carouselDraw(true, 1, std::size(projectorTiles), projectorSelection,
        [accent](M5Canvas& target, int index, bool selected, int x, int y) {
            const auto& tile = projectorTiles[index];
            const auto mark = selected ? background : accent;
            const int cx = x + tileSize / 2, cy = y + tileSize / 2;
            target.fillRoundRect(x, y, tileSize, tileSize, 10, selected ? accent : card);
            if (selected) target.drawRoundRect(x, y, tileSize, tileSize, 10, ink);
            const bool arrow = tile.dx || tile.dy;
            if (arrow) {
                const int centerY = cy - 10;
                const int tipX = cx + 10 * tile.dx, tipY = centerY + 10 * tile.dy;
                const int baseX = cx + 2 * tile.dx, baseY = centerY + 2 * tile.dy;
                target.drawLine(cx - 10 * tile.dx, centerY - 10 * tile.dy, tipX, tipY, mark);
                target.fillTriangle(tipX, tipY, baseX - 7 * tile.dy, baseY + 7 * tile.dx,
                                    baseX + 7 * tile.dy, baseY - 7 * tile.dx, mark);
            }
            target.setFont(&displayFont::body);
            if (target.textWidth(tile.title) > tileSize - 8) target.setFont(&displayFont::compact);
            target.setTextColor(selected ? background : ink);
            target.drawString(tile.title, cx - target.textWidth(tile.title) / 2, cy + (arrow ? 10 : -8));
        }, [accent](int) { return accent; }, false);
    buttonHint(7, 118, "A", projectorSendError ? "Сбой" : "ИК", projectorSendError ? coral : accent);
    buttonHint(70, 118, "B", "Далее · держ. выход");
}

void macDraw(bool landscape) {
    const bool connected = mac_ble_connected();
    const auto state = std::string_view(mac_ble_status());
    const char* link = connected ? "Mac" : state == "error" ? "Ошибка BLE" :
        state == "linking" || state == "pin" ? "Подключение" : "Поиск Mac";
    canvas.setFont(&displayFont::compact);
    canvas.setTextColor(connected ? mint : state == "error" ? coral : muted);
    canvas.drawString(link, (canvas.width() - canvas.textWidth(link)) / 2, 3);
    std::array<uint8_t, 4> actions;
    const auto color = [&](int index) {
        return actions[index] == 4 ? mint : tiles[int(Mode::Mac)].accent;
    };
    const int count = macTiles(actions);
    carouselDraw(landscape, 1, count, macSelection,
        [&](M5Canvas& target, int index, bool selected, int x, int y) {
            const auto action = actions[index];
            const auto accent = color(index);
            const auto mark = selected ? background : accent;
            const int cx = x + tileSize / 2, cy = y + tileSize / 2 - 14;
            target.fillRoundRect(x, y, tileSize, tileSize, 10, selected ? accent : card);
            if (selected) target.drawRoundRect(x, y, tileSize, tileSize, 10, ink);
            if (action == 4) {
                target.fillTriangle(cx - 13, cy - 10, cx - 13, cy + 10, cx + 1, cy, mark);
                target.fillRect(cx + 5, cy - 9, 3, 18, mark);
                target.fillRect(cx + 11, cy - 9, 3, 18, mark);
            } else modeIcon(target, Mode::Mac, cx, cy, mark);
            const char* title = action == 4 ? "Play/Pause" : macContent.apps[action - 1].c_str();
            target.setFont(&displayFont::compact);
            target.setTextColor(selected ? background : ink);
            const int ty = y + tileSize / 2 + 10;
            // Cap the text width without changing the carousel's outer clip rectangle.
            std::string label(title);
            if (target.textWidth(title) > tileSize - 8) {
                do {
                    size_t cut = label.size() - 1;
                    while (cut && (uint8_t(label[cut]) & 0xc0) == 0x80) --cut;
                    label.resize(cut);
                } while (!label.empty() && target.textWidth((label + "…").c_str()) > tileSize - 8);
                label += "…";
            }
            target.drawString(label.c_str(), cx - target.textWidth(label.c_str()) / 2, ty);
        }, color);
}

void macBannerDraw() {
    canvas.fillScreen(background);
    constexpr int margin = 10, gap = 6;
    const int width = canvas.width() - 2 * margin;
    const auto measure = [&](std::string_view text) { return canvas.textWidth(std::string(text).c_str()); };
    const auto line = [&](const std::string& text, int y) {
        canvas.drawString(text.c_str(), (canvas.width() - canvas.textWidth(text.c_str())) / 2, y);
    };
    canvas.setFont(&displayFont::body);
    const auto source = macBannerLines(macContent.source, 1, width, measure)[0];
    const int headerHeight = source.empty() ? 0 : canvas.fontHeight() + gap;
    canvas.setFont(&displayFont::heading);
    const int lineHeight = canvas.fontHeight() + 2;
    const int height = canvas.height();
    const int rows = std::max(1, (height - 2 * margin - headerHeight) / lineHeight);
    const auto title = macBannerLines(macContent.title, rows, width, measure);
    const auto used = std::count_if(title.begin(), title.end(), [](const auto& row) { return !row.empty(); });
    int y = (height - headerHeight - int(used) * lineHeight) / 2;
    if (!source.empty()) {
        canvas.setFont(&displayFont::body);
        canvas.setTextColor(mint);
        line(source, y);
        y += headerHeight;
    }
    canvas.setFont(&displayFont::heading);
    canvas.setTextColor(ink);
    for (const auto& text : title) {
        if (text.empty()) break;
        line(text, y);
        y += lineHeight;
    }
}

void choice(int x, int y, bool first, bool pairing) {
    constexpr int w = 41;
    canvas.fillRoundRect(x, y, w, 27, 5, background);
    canvas.drawRoundRect(x, y, w, 27, 5, dim);
    canvas.setFont(&displayFont::compact);
    canvas.setTextColor(ink);
    canvas.drawString(first ? "A" : "B", x + 7, y + 7);
    const int left = x + 22;
    if (!first) {
        canvas.drawLine(left, y + 9, left + 9, y + 18, coral);
        canvas.drawLine(left + 9, y + 9, left, y + 18, coral);
    } else if (pairing) {
        canvas.drawLine(left, y + 13, left + 3, y + 17, mint);
        canvas.drawLine(left + 3, y + 17, left + 10, y + 9, mint);
    } else {
        canvas.drawFastHLine(left, y + 13, 11, mint);
        canvas.drawLine(left, y + 13, left + 4, y + 9, mint);
        canvas.drawLine(left, y + 13, left + 4, y + 17, mint);
    }
}
void diaryDraw() {
    constexpr uint32_t grid = 0x13273d;
    constexpr int center = width / 2;
    canvas.fillScreen(background);
    for (int x = 7; x < width; x += 20) canvas.drawFastVLine(x, 0, height, grid);
    for (int y = 4; y < height; y += 20) canvas.drawFastHLine(0, y, width, grid);
    canvas.drawFastVLine(center, 0, height, dim);

    // New 60 ms peaks enter at the bottom and move up through the full display.
    for (int age = 0; age < waveRows; ++age) {
        const int entry = (waveHead + waveRows - 1 - age) % waveRows;
        const int span = 2 + diaryWave[entry] * (width - 2) / 255;
        const int y = height - 3 - age * 4;
        const uint32_t color = age < 14 ? mint : age < 32 ? 0x3b96b8 : 0x284861;
        canvas.fillRect((width - span) / 2, y, span, 2, color);
    }
    const int fill = int(std::round(level * height));
    if (fill > 0) {
        canvas.fillRect(0, height - fill, 2, fill, mint);
        canvas.fillRect(width - 2, height - fill, 2, fill, mint);
    }
    const int heldPeak = int(std::round(peak * height));
    if (heldPeak > 0) {
        canvas.drawFastHLine(0, height - heldPeak, 6, ink);
        canvas.drawFastHLine(width - 6, height - heldPeak, 6, ink);
    }

    canvas.fillRoundRect(8, 31, 119, 27, 6, card);
    const int dot = 3 + int((now() / 450) % 2);
    canvas.fillCircle(18, 44, dot, coral);
    canvas.setTextColor(ink);
    canvas.setFont(&displayFont::body);
    canvas.drawString("REC", 27, 37);

    char duration[12];
    const int seconds = diaryFrames / 50;
    snprintf(duration, sizeof(duration), "%02d:%02d", seconds / 60, seconds % 60);
    canvas.setFont(&fonts::FreeMonoBold9pt7b);
    canvas.drawString(duration, 119 - canvas.textWidth(duration), 39);

    if (screen == Screen::Discard) {
        canvas.fillRoundRect(8, 84, 119, 76, 9, card);
        centered("Удалить запись?", 98);
        choice(21, 124, true, false);
        choice(73, 124, false, false);
    }
}

void tinyDraw() {
    constexpr int cx = 55, cy = 66;
    constexpr int textX = 109;
    canvas.fillRoundRect(8, 23, 94, 86, 12, tiles[int(Mode::TinyAI)].shade);
    constexpr uint32_t tinyRing = 0x655389;
    canvas.drawCircle(cx, cy, 33, tinyRing);
    const char* title = "Обработка";
    switch (screen) {
        case Screen::Connect: title = "Подключение"; break;
        case Screen::Listen: title = "Слушаю"; break;
        case Screen::SendPrompt: title = "Лимит записи"; break;
        case Screen::Accepted: title = "Принято"; break;
        case Screen::Processing:
            title = !settings.serverHost.empty() || strcmp(networkStage(), "realtime") == 0 ? "Готовлю ответ" : "Распознаю";
            break;
        case Screen::Reply: title = "Говорю"; break;
        default: break;
    }
    if (screen == Screen::Listen || screen == Screen::SendPrompt) {
        canvas.fillRoundRect(cx - 6, cy - 14, 12, 21, 6, tinyAccent);
        canvas.fillArc(cx, cy + 2, 11, 9, 0, 180, tinyAccent);
        canvas.drawFastVLine(cx, cy + 12, 7, tinyAccent);
        canvas.drawFastHLine(cx - 6, cy + 19, 13, tinyAccent);
        if (screen == Screen::Listen && voiceFrames > 500) {
            const auto amount = std::clamp((totalSamples - lastSpeech) / float(3 * sampleRate), 0.0f, 1.0f);
            if (amount > 0.01f) canvas.fillArc(cx, cy, 36, 32, 270, 270 + amount * 360, mint);
        }
    } else if (screen == Screen::Reply) {
        canvas.fillRect(cx - 17, cy - 5, 8, 11, tinyAccent);
        canvas.fillTriangle(cx - 12, cy, cx, cy - 13, cx, cy + 13, tinyAccent);
        canvas.fillArc(cx, cy, 9, 7, -48, 48, tinyAccent);
        canvas.fillArc(cx, cy, 16, 14, -48, 48, tinyAccent);
    } else if (screen == Screen::Accepted) {
        canvas.drawLine(cx - 12, cy, cx - 4, cy + 8, mint);
        canvas.drawLine(cx - 4, cy + 8, cx + 12, cy - 10, mint);
    } else {
        const auto angle = (now() / 6) % 360;
        canvas.fillArc(cx, cy, 33, 29, angle, angle + 76, tinyAccent);
        modeIcon(canvas, Mode::TinyAI, cx, cy, tinyAccent);
    }

    canvas.setFont(&displayFont::heading);
    if (canvas.textWidth(title) > landscapeWidth - textX - 8) canvas.setFont(&displayFont::body);
    canvas.setTextColor(ink);
    canvas.drawString(title, textX, 38);
    if (screen == Screen::Listen || screen == Screen::SendPrompt || screen == Screen::Reply) {
        for (int i = 0; i < 13; ++i) {
            const int bar = 6 + 2 * ((i * 5) % 8);
            const bool active = level * 13 > i;
            canvas.fillRoundRect(textX + 3 + i * 9, 74 - bar / 2, 5, bar, 2, active ? tinyAccent : card);
        }
    } else {
        for (int i = 0; i < 3; ++i) {
            const bool lit = int(now() / 170 % 3) == i || screen == Screen::Accepted;
            canvas.fillCircle(textX + 5 + 12 * i, 75, 3, lit ? tinyAccent : dim);
        }
    }
    if ((screen == Screen::Listen || screen == Screen::SendPrompt) && voiceFrames >= 5) {
        buttonHint(9, 114, "A", "Отправить", tinyAccent);
    } else if (screen == Screen::Reply) {
        buttonHint(9, 114, "A", "Стоп", tinyAccent);
    }
    buttonHint(150, 114, "B", "В меню");
}

void weatherIcon(int x, int y, int code) {
    if (code <= 2) {
        canvas.drawCircle(x, y, 5, mint);
        canvas.drawFastVLine(x, y - 10, 3, mint);
        canvas.drawFastVLine(x, y + 8, 3, mint);
        canvas.drawFastHLine(x - 10, y, 3, mint);
        canvas.drawFastHLine(x + 8, y, 3, mint);
        if (code == 0) return;
        x += 4;
        y += 4;
    }
    canvas.fillCircle(x - 4, y, 4, mint);
    canvas.fillCircle(x + 1, y - 3, 6, mint);
    canvas.fillRoundRect(x - 8, y - 2, 17, 7, 3, mint);
    if (code >= 51) {
        canvas.drawLine(x - 4, y + 8, x - 6, y + 11, muted);
        canvas.drawLine(x + 2, y + 8, x, y + 11, muted);
        canvas.drawLine(x + 8, y + 8, x + 6, y + 11, muted);
    }
}

void infoDraw() {
    constexpr uint32_t blue = 0x8fc5ff;
    constexpr int metricX = 124;
    constexpr uint32_t weatherCard = 0x172d47;
    canvas.fillRoundRect(8, 23, 110, 85, 10, weatherCard);
    canvas.setFont(&displayFont::compact);
    canvas.setTextColor(muted);
    const char* city = settings.location.name.empty() ? "Погода" : settings.location.name.c_str();
    const int cityWidth = 94;
    if (canvas.textWidth(city) > cityWidth) {
        canvas.setClipRect(15, 27, cityWidth - canvas.textWidth("…"), 16);
        canvas.drawString(city, 15, 29);
        canvas.clearClipRect();
        canvas.drawString("…", 15 + cityWidth - canvas.textWidth("…"), 29);
    } else canvas.drawString(city, 15, 29);

    Forecast forecast;
    unsigned age = 0;
    char value[36];
    if (weatherReading(forecast, age)) {
        canvas.setFont(&displayFont::heading);
        canvas.setTextColor(ink);
        snprintf(value, sizeof(value), "%d°C", forecast.temperature);
        canvas.drawString(value, 15, 47);
        weatherIcon(96, 57, forecast.code);
        canvas.setFont(&displayFont::compact);
        canvas.setTextColor(muted);
        snprintf(value, sizeof(value), "%+d…%+d°", forecast.low, forecast.high);
        canvas.drawString(value, 15, 73);
        if (age >= 60) snprintf(value, sizeof(value), "%u ч назад", age / 60);
        else snprintf(value, sizeof(value), "Завтра");
        canvas.drawString(value, 15, 89);
    } else {
        canvas.setFont(&displayFont::heading);
        canvas.drawString("—", 15, 48);
        canvas.setFont(&displayFont::compact);
        const char* reason = settings.location.name.empty() ? "Город на Mac"
            : !networkWiFiConnected() ? "Нет сети"
            : networkWeatherLoading() || weatherDue() ? "Обновление…" : "Нет прогноза";
        canvas.drawString(reason, 15, 77);
    }

    static int64_t refreshed = -1000;
    static int count = 0;
    static size_t free = 0, capacity = 0;
    static bool known = false;
    if (now() - refreshed >= 1000 || opened > refreshed) {
        count = storageReady ? diary.count() : 0;
        known = storageReady && diary.space(free, &capacity);
        refreshed = now();
    }
    const auto power = powerStatus();
    const auto metric = [&](int y, const char* label, const char* amount, int percent, uint32_t accent) {
        canvas.fillRoundRect(metricX, y, 108, 26, 7, card);
        canvas.setFont(&displayFont::compact);
        canvas.setTextColor(muted);
        canvas.drawString(label, metricX + 25, y + (percent >= 0 ? 2 : 5));
        canvas.setTextColor(ink);
        canvas.drawString(amount, 226 - canvas.textWidth(amount), y + (percent >= 0 ? 2 : 5));
        if (percent >= 0) {
            canvas.fillRoundRect(metricX + 25, y + 20, 76, 3, 1, dim);
            const int amountWidth = 76 * percent / 100;
            if (amountWidth > 0) canvas.fillRect(metricX + 25, y + 20, amountWidth, 3, accent);
        }
    };
    if (power.battery < 0) snprintf(value, sizeof(value), "—");
    else snprintf(value, sizeof(value), "%d%%", power.battery);
    metric(23, "Заряд", value, power.battery, power.battery < 15 ? coral : mint);
    batteryIcon(metricX + 5, 29, power);

    if (storageReady) snprintf(value, sizeof(value), "%d", count);
    else snprintf(value, sizeof(value), "—");
    metric(52, "Очередь", value, -1, blue);
    for (int i = 0; i < 3; ++i)
        canvas.drawFastHLine(metricX + 6, 60 + 5 * i, 13 - i * 2, blue);

    if (!known) snprintf(value, sizeof(value), "—");
    else if (free >= 1024 * 1024) snprintf(value, sizeof(value), "%.1fM", double(free) / (1024 * 1024));
    else snprintf(value, sizeof(value), "%uK", unsigned(free / 1024));
    const int freePercent = known && capacity ? int(uint64_t(free) * 100 / capacity) : -1;
    metric(81, "Своб.", value, freePercent, blue);
    canvas.drawRoundRect(metricX + 6, 87, 13, 12, 2, blue);
    canvas.drawFastHLine(metricX + 9, 95, 7, blue);
    if (mac_ble_paired()) buttonHint(8, 114, "A", "Связь Mac");
    else if (shutter_paired()) buttonHint(8, 114, "A", "Сброс BTShoot");
    buttonHint(151, 114, "B", "В меню");
}

void btShootDraw() {
    centered("BTShoot", 52);
    switch (btshoot_status()) {
        case BTSHOOT_STARTING:
            centered("Запуск Bluetooth…", 94, muted);
            break;
        case BTSHOOT_WAITING:
            centered("Подключите StickS3", 94);
            centered("в настройках Bluetooth", 132, muted);
            break;
        case BTSHOOT_PAIRING:
            centered("Подключение…", 94, muted);
            break;
        case BTSHOOT_READY:
            centered("Подключено", 94, mint);
            centered("Откройте камеру", 132, muted);
            centered("A · Съёмка", 176);
            break;
        case BTSHOOT_ERROR:
            centered("Ошибка Bluetooth", 94, coral);
            break;
    }
    centered("B · Назад", 207, muted);
}

void draw() {
    if (screen == Screen::Mac && macDisplay.sleeping()) return;
    const auto time = now();
    const auto menu = menuFrame(time);
    const int rotation = screen == Screen::Menu ? menu.rotation : (landscapeScreen() ? 1 : 0);
    const bool landscape = rotation & 1;
    const int frameWidth = landscape ? landscapeWidth : width;
    const int frameHeight = landscape ? landscapeHeight : height;
    const bool resize = canvas.width() != frameWidth || canvas.height() != frameHeight;
    const bool rotate = M5.Display.getRotation() != rotation;
    if (resize || rotate) {
        M5.Display.waitDMA();
        if (rotate) M5.Display.setRotation(rotation);
    } else if (time - lastDraw < (menu.tileScale < 1.0f ? 16 : 33)) return;
    if (resize) {
        canvas.deleteSprite();
        if (!canvas.createSprite(frameWidth, frameHeight)) return;
    }
    lastDraw = time;
    if (screen == Screen::Mac && macBannerUntil > time && macPin < 0) {
        macBannerDraw();
        canvas.pushSprite(0, 0);
        return;
    }
    if (recording()) {
        diaryDraw();
        header();
    } else {
        canvas.fillScreen(background);
        header();
        if (screen == Screen::Menu) {
            menuDraw(landscape, menu.tileScale);
        } else if (screen == Screen::Info) infoDraw();
        else if (screen == Screen::Mac) macDraw(landscape);
        else if (screen == Screen::Intercom) intercomDraw();
        else if (screen == Screen::Projector) projectorDraw();
        else if (screen == Screen::MacReset) {
            centered("Забыть сопряжённый Mac?", 45);
            buttonHint(36, 94, "A", "Забыть", coral);
            buttonHint(138, 94, "B", "Назад");
        }
        else if (screen == Screen::BtShoot) btShootDraw();
        else if (timerScreen()) timerDraw();
        else if (screen == Screen::SOS) {
            centered("SOS", 36, coral);
            const char* hint = *sosRequest ? "YouTube на Mac" :
                usbPairedConnected() ? "Вызовите SOS снова" : "Подключите Mac по USB";
            centered(hint, 71, muted);
            buttonHint(132, 111, "B", "Назад");
        }
        else if (screen == Screen::Notice) {
            const uint32_t accent = noticeError ? coral : mint;
            const int x = frameWidth / 2;
            const int y = landscape ? 45 : 100;
            canvas.drawCircle(x, y, landscape ? 21 : 26, accent);
            if (noticeError) {
                canvas.fillRoundRect(x - 2, y - 11, 4, 13, 2, accent);
                canvas.fillCircle(x, y + 7, 2, accent);
            } else {
                canvas.drawLine(x - 11, y, x - 3, y + 8, accent);
                canvas.drawLine(x - 3, y + 8, x + 12, y - 8, accent);
            }
            centered(notice, landscape ? 74 : 142);
            if (noticeError && *noticeDetail) centered(noticeDetail, landscape ? 101 : 178, muted);
        } else tinyDraw();
    }
    if (usbPairPending() && screen == Screen::Menu) {
        const int x = landscape ? 24 : 5;
        const int y = landscape ? 25 : 71;
        canvas.fillRoundRect(x, y, frameWidth - 2 * x, 84, 10, card);
        canvas.drawRoundRect(x, y, frameWidth - 2 * x, 84, 10, mint);
        centered("Подключить Mac?", y + 15);
        choice(frameWidth / 2 - 55, y + 42, true, true);
        choice(frameWidth / 2 + 14, y + 42, false, true);
    }
    const int macCode = mac_pairing_code();
    const int code = macCode >= 0 ? macCode : shutter_pairing_code();
    if (code >= 0) {
        const int y = frameHeight / 2 - 36;
        canvas.fillRoundRect(8, y, frameWidth - 16, 72, 8, card);
        centered(macCode >= 0 ? "Код для Mac" : "Код BTShoot", y + 9, mint);
        char digits[7];
        snprintf(digits, sizeof(digits), "%06u", unsigned(code) % 1000000);
        centered(digits, y + 34);
    }
    canvas.pushSprite(0, 0);
}


} // namespace

bool projector::keyboardReady() { return screen == Screen::Projector; }

bool projector::sendKeyboardCommand(Command command) {
    if (!keyboardReady()) return false;
    projectorSendError = !send(command);
    return !projectorSendError;
}

const char* cherryFocusID() {
    return screen == Screen::Cherry && cherry.phase() == CherryTimer::Phase::Focus ? cherryFocus : "";
}

const char* cherrySessionID() {
    return screen == Screen::Cherry && cherry.phase() != CherryTimer::Phase::Ready ? cherrySession : "";
}

const char* cherryPhaseName() {
    if (screen != Screen::Cherry) return "";
    switch (cherry.phase()) {
        case CherryTimer::Phase::Focus: return "focus";
        case CherryTimer::Phase::Break: return "break";
        case CherryTimer::Phase::Ready: return "";
    }
    return "";
}

const char* sosRequestID() {
    return screen == Screen::SOS && usbPairedConnected() ? sosRequest : "";
}

int speakerVolumeLimit() {
    const auto millivolts = M5.Power.getVBUSVoltage();
    return millivolts >= 4400 && millivolts <= 5600 ? maxVolume : batteryMaxVolume;
}

bool startSpeakerTest(bool voice) {
    if (screen != Screen::Menu && screen != Screen::Info) return false;
    if (voice ? !settings.voiceVolume : !settings.tones || !settings.volume) return false;
    testVoice = voice;
    speakerTest = SpeakerTest::Pending;
    showNotice(voice ? "Голос TinyAI" : "Проверка звука", "", false, 2100);
    if (voice) {
        const size_t bytes = voiceTestEnd - voiceTestStart;
        voiceSample = static_cast<int16_t*>(heap_caps_malloc(bytes, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
        if (voiceSample) {
            memcpy(voiceSample, voiceTestStart, bytes);
            normalizeSpeech(voiceSample, bytes / sizeof(int16_t));
        }
        speakerOn();
    }
    return true;
}

const char* speakerTestStatus() {
    switch (speakerTest) {
        case SpeakerTest::Pending: return "pending";
        case SpeakerTest::Playing: return "playing";
        case SpeakerTest::Done: return "done";
        case SpeakerTest::Failed: return "failed";
        default: return "idle";
    }
}

bool saveSettings(const Settings& updated) {
    nvs_handle_t store;
    if (nvs_open("stickvoice", NVS_READWRITE, &store) != ESP_OK) return false;
    auto* json = cJSON_CreateObject();
    encodeNetworks(json, updated.networks, true);
    encodeLocation(json, updated.location);
    cJSON_AddStringToObject(json, "openAIKey", updated.openAIKey.c_str());
    cJSON_AddStringToObject(json, "host", updated.host.c_str());
    cJSON_AddStringToObject(json, "serverHost", updated.serverHost.c_str());
    cJSON_AddStringToObject(json, "serverCA", updated.serverCA.c_str());
    cJSON_AddStringToObject(json, "serverToken", updated.serverToken.c_str());
    cJSON_AddStringToObject(json, "diarynchyURL", updated.diarynchyURL.c_str());
    cJSON_AddStringToObject(json, "diarynchyToken", updated.diarynchyToken.c_str());
    cJSON_AddNumberToObject(json, "brightness", updated.brightness);
    cJSON_AddNumberToObject(json, "volume", updated.volume);
    cJSON_AddNumberToObject(json, "voiceVolume", updated.voiceVolume);
    cJSON_AddBoolToObject(json, "tones", updated.tones);
    auto* text = cJSON_PrintUnformatted(json);
    const bool ok = text && strlen(text) < 8192 &&
        nvs_set_blob(store, "settings-v2", text, strlen(text) + 1) == ESP_OK && nvs_commit(store) == ESP_OK;
    if (ok && nvs_erase_key(store, "settings") == ESP_OK) nvs_commit(store);
    cJSON_free(text);
    cJSON_Delete(json);
    nvs_close(store);
    if (!ok) return false;
    settings = updated;
    M5.Display.setBrightness(settings.brightness * 255 / 100);
    return true;
}

extern "C" void app_main() {
    nvs_flash_init();
    loadSettings();
    auto config = M5.config();
    config.internal_mic = true;
    config.internal_spk = true;
    M5.begin(config);
    projector::init();
    M5.Mic.end();
    M5.Speaker.end();
    M5.Display.setBrightness(settings.brightness * 255 / 100);
    canvas.setColorDepth(16);
    canvas.setPsram(true);
    micQueue = xQueueCreate(2, sizeof(int16_t*));
    vad = fvad_new();
    storageReady = diary.init();
    weatherInit();
    networkInit();
    usbInit();
    bluetooth_start();

    while (true) {
        M5.update();
        buttons();
        processMic();
        tickState();
        tickMacScreen();
        const bool idle = screen == Screen::Menu || screen == Screen::Info || timerScreen() ||
            screen == Screen::SOS || screen == Screen::Projector;
        usbTick(idle);
        networkTick(idle || screen == Screen::BtShoot, screen == Screen::Info);
        updateMenuRotation();
        draw();
        vTaskDelay(pdMS_TO_TICKS(5) + 1);
    }
}
