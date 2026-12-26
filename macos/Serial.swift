import Darwin
import Foundation
import IOKit
import Security

enum StickError: LocalizedError {
    case disconnected, timeout, protocolError, device(String), web(Int), file, keychain(OSStatus)
    var errorDescription: String? {
        switch self {
        case .disconnected: return tr("StickS3 disconnected", "StickS3 отключён")
        case .timeout: return tr("StickS3 did not respond", "StickS3 не ответил")
        case .protocolError: return tr("Incompatible StickS3 response", "Несовместимый ответ StickS3")
        case .device("voice_muted"): return tr("Raise TinyAI volume above zero", "Установите громкость TinyAI выше нуля")
        case .device("sound_muted"): return tr("Enable sounds and raise the volume", "Включите звуки и установите громкость выше нуля")
        case .device("busy"): return tr("Wait for recording or playback to finish", "Дождитесь завершения записи или ответа на StickS3")
        case .device("invalid_settings"): return tr("Check Wi-Fi and service settings", "Проверьте настройки Wi-Fi и сервиса")
        case .device(let code): return "StickS3: \(code)"
        case .web(401), .web(403): return tr("Check OpenAI key and permissions", "Проверьте ключ и разрешения OpenAI")
        case .web(429): return tr("OpenAI rate limit reached", "OpenAI вернул ограничение запросов")
        case .web(let status): return tr("OpenAI error \(status)", "OpenAI вернул ошибку \(status)")
        case .file: return tr("Audio verification failed", "Проверка аудиофайла не прошла")
        case .keychain: return tr("Cannot open Keychain", "Не удалось открыть Связку ключей")
        }
    }
}

struct SavedWiFi: Decodable, Equatable, Sendable {
    let ssid: String
    let hasPassword: Bool
}

struct WeatherCity: Codable, Equatable, Sendable {
    let name: String
    let latitude: Double
    let longitude: Double
}

struct WiFiEdit: Encodable, Sendable {
    let ssid: String
    let password: String?
}

struct DeviceOptions: Sendable {
    let networks: [WiFiEdit]
    let location: WeatherCity?

    func matchesNetworks(_ saved: [SavedWiFi]?) -> Bool {
        guard let saved, networks.count == saved.count else { return false }
        return zip(networks, saved).allSatisfy { edit, profile in
            edit.ssid.utf8.elementsEqual(profile.ssid.utf8) &&
                (edit.password.map { !$0.isEmpty } ?? profile.hasPassword) == profile.hasPassword
        }
    }

    func encode(into body: inout [String: Any]) throws {
        let encoder = JSONEncoder()
        body["networks"] = try JSONSerialization.jsonObject(with: encoder.encode(networks))
        if let location {
            body["location"] = try JSONSerialization.jsonObject(with: encoder.encode(location))
        } else {
            body["location"] = NSNull()
        }
    }
}

enum RecordingKind: String, Codable {
    case diary, diarynchy, todoist
}

struct USBResponse: Decodable {
    struct Item: Decodable {
        let id: String
        let bytes: Int
        let time: Double
        let kind: RecordingKind?
        let server: Bool?

        init(id: String, bytes: Int, time: Double, kind: RecordingKind? = nil, server: Bool? = nil) {
            self.id = id
            self.bytes = bytes
            self.time = time
            self.kind = kind
            self.server = server
        }
    }
    let seq: Int
    let ok: Bool
    let error: String?
    let device: String?
    let version: Int?
    let paired: Bool?
    let hasPairing: Bool?
    let pairPending: Bool?
    let notes: [Item]?
    let sha256: String?
    let offset: Int?
    let data: String?
    let ssid: String?
    let networks: [SavedWiFi]?
    let activeSSID: String?
    let location: WeatherCity?
    let hasKey: Bool?
    let supportsServer: Bool?
    let supportsDiarynchy: Bool?
    let supportsWebhookURL: Bool?
    let firmwareVersion: String?
    let serverHost: String?
    let brightness: Int?
    let volume: Int?
    let voiceVolume: Int?
    let volumeMax: Int?
    let volumeLimit: Int?
    let tones: Bool?
    let wifi: String?
    let wifiConnected: Bool?
    let wifiStage: String?

    var wifiMessage: String {
        if wifiConnected == true { return tr("Connected", "Подключено") }
        switch wifiStage {
        case "unconfigured": return tr("Save a network to connect.", "Сохраните сеть для подключения.")
        case "scanning": return tr("Scanning for saved networks…", "Ищу сохранённые сети…")
        case "joining": return tr("Connecting to Wi-Fi…", "Подключаюсь к Wi-Fi…")
        case "not_found": return tr("No saved network visible on 2.4 GHz.", "Не вижу сохранённых сетей на 2,4 ГГц.")
        case "security": return tr("Check whether the network requires a password.", "Проверьте, нужен ли сети пароль.")
        case "auth": return tr("Authentication failed. Check password and security mode.", "Ошибка авторизации. Проверьте пароль и тип защиты.")
        case "init_failed": return tr("Wi-Fi failed to start. Restart StickS3.", "Wi-Fi не запустился. Перезагрузите StickS3.")
        case "scan_failed": return tr("Wi-Fi scan failed.", "Не удалось найти сети из-за ошибки сканирования.")
        case "connect_failed", "disconnected": return tr("Connection failed. StickS3 will retry.", "Нет связи. StickS3 повторит попытку.")
        default: return tr("Offline", "Нет подключения")
        }
    }

    let checking: Bool?
    let speakerTest: String?
    let cherryFocus: String?
    let cherrySession: String?
    let cherryPhase: String?
    let sosRequest: String?
    let macBluetooth: String?
    let transcriptionModel: String?
    let api: APIDiagnostic?
}

actor StickSerial {
    private var suspended = false
    func suspend(_ value: Bool) {
        suspended = value
        if value { end() }
    }
    private var fd: Int32 = -1
    private var next = 0
    private var buffer = Data()
    private var path: String?

    static func ports() -> [String] {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOSerialBSDClient"), &iterator)
        guard result == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var ports: [String] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let property = IORegistryEntryCreateCFProperty(service, "IOCalloutDevice" as CFString, kCFAllocatorDefault, 0),
                  let path = property.takeRetainedValue() as? String, path.hasPrefix("/dev/cu.usbmodem") else { continue }
            func number(_ key: String) -> Int? {
                let property = IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                                              IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
                return (property as? NSNumber)?.intValue
            }
            if number("idVendor") == 0x303a && number("idProduct") == 0x1001 { ports.append(path) }
        }
        return ports.sorted()
    }

    func connect(_ path: String) throws {
        guard !suspended else { throw StickError.disconnected }
        if self.path == path && fd >= 0 { return }
        end()
        fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw StickError.disconnected }
        var options = termios()
        guard tcgetattr(fd, &options) == 0 else { end(); throw StickError.disconnected }
        cfmakeraw(&options)
        options.c_cflag |= UInt(CLOCAL | CREAD)
        _ = cfsetispeed(&options, 115200)
        _ = cfsetospeed(&options, 115200)
        guard tcsetattr(fd, TCSANOW, &options) == 0 else { end(); throw StickError.disconnected }
        self.path = path
    }

    func end() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
        path = nil
        buffer.removeAll(keepingCapacity: true)
    }

    func request(_ command: String, host: String, fields: [String: String] = [:],
                 integers: [String: Int] = [:], flags: [String: Bool] = [:],
                 options: DeviceOptions? = nil) throws -> USBResponse {
        guard fd >= 0 else { throw StickError.disconnected }
        next = next % 999_999_999 + 1
        var body: [String: Any] = ["cmd": command, "seq": next, "host": host]
        fields.forEach { body[$0.key] = $0.value }
        integers.forEach { body[$0.key] = $0.value }
        flags.forEach { body[$0.key] = $0.value }
        try options?.encode(into: &body)
        var request = try JSONSerialization.data(withJSONObject: body)
        request.append(10)
        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        try request.withUnsafeBytes { bytes in
            var position = 0
            while position < bytes.count {
                let length = Darwin.write(fd, bytes.baseAddress!.advanced(by: position), bytes.count - position)
                if length > 0 { position += length }
                else if errno == EAGAIN || errno == EINTR { try wait(Int16(POLLOUT), until: deadline) }
                else { throw StickError.disconnected }
            }
        }
        var bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            while let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<end])
                buffer.removeSubrange(...end)
                guard let result = try? JSONDecoder().decode(USBResponse.self, from: line), result.seq == next else { continue }
                guard result.ok else { throw StickError.device(result.error ?? "error") }
                return result
            }
            try wait(Int16(POLLIN), until: deadline)
            let count = read(fd, &bytes, bytes.count)
            if count > 0 {
                buffer.append(contentsOf: bytes.prefix(count))
                if buffer.count > 16_384 { throw StickError.protocolError }
            } else if count == 0 || (errno != EAGAIN && errno != EINTR) { throw StickError.disconnected }
        }
    }

    private func wait(_ events: Int16, until deadline: UInt64) throws {
        while true {
            let time = DispatchTime.now().uptimeNanoseconds
            guard deadline > time else { throw StickError.timeout }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, Int32((deadline - time) / 1_000_000 + 1))
            if result > 0 {
                if descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { throw StickError.disconnected }
                if descriptor.revents & events != 0 { return }
            } else if result == 0 { throw StickError.timeout }
            else if errno != EINTR { throw StickError.disconnected }
        }
    }
}
