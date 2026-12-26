import Combine

import CryptoKit
import Darwin
import Foundation
import os

struct Note: Codable, Identifiable {
    let id: String
    let date: Date
    let dateIsImport: Bool
    let bytes: Int
    let sha256: String
    var title: String?
    var transcript: String?
    var points: [String]?
    var failure: String?
    var kind: RecordingKind?
    var todoist: TodoistDelivery?
    var todoistHasNoTask: Bool?
    var todoistRetryAt: Date?
    var serverHost: String?
    var serverRetryAt: Date?
    var serverTaskID: String?
    var serverTaskSent: Bool?
    var serverTaskDescription: String?
    var serverTerminal: Bool?
    var diarynchyUSBPending: Bool?
    var diarynchySentAt: Date?
    var diarynchyRetryAt: Date?
    var diarynchyAttempts: Int?

    var isTodoist: Bool { kind == .todoist }
    var isDiarynchy: Bool { kind == .diarynchy }

    var taskSent: Bool { serverTaskSent == true || todoist?.sentAt != nil }
    var taskID: String? { serverTaskID ?? todoist?.taskID }
    var taskDescription: String? { serverTaskDescription ?? todoist?.description }
    var taskLink: URL { TodoistDelivery.link(for: taskID) }

    var label: String { title ?? (isTodoist ? tr("Voice task", "Голосовая задача") : tr("Voice note", "Голосовая заметка")) }
    var status: String {
        if isDiarynchy {
            if diarynchySentAt != nil { return tr("Sent to Diarynchy", "Отправлено в Diarynchy") }
            if diarynchyUSBPending == true { return tr("Awaiting USB confirmation", "Ожидает подтверждения по USB") }
            if diarynchyRetryAt != nil { return tr("Waiting to retry", "Ожидает повторной отправки") }
            return tr("Waiting to upload", "Ожидает отправки")
        }
        if isTodoist {
            if taskSent { return tr("In Todoist Inbox", "В Todoist Inbox") }
            if todoistHasNoTask == true { return tr("No task identified", "Задача не распознана") }
            if todoistRetryAt != nil { return tr("Waiting to retry", "Ожидает повторной отправки") }
            if failure != nil { return tr("Retry required", "Требуется повтор") }
            return transcript == nil ? tr("Awaiting transcription", "Ожидает транскрипции") : tr("Waiting to upload", "Ожидает отправки")
        }
        if points != nil { return tr("Done", "Готово") }
        if failure != nil { return tr("Retry required", "Требуется повтор") }
        return transcript == nil ? tr("Awaiting transcription", "Ожидает транскрипции") : tr("Awaiting summary", "Ожидает тезисов")
    }
}

struct NoteStore {
    let root: URL

    init(root: URL? = nil) throws {
        let base = try root ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            .appendingPathComponent("StickS3 Voice", isDirectory: true)
        self.root = base
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func audioURL(_ id: String) -> URL { root.appendingPathComponent(id + ".ogg") }
    private func metadataURL(_ id: String) -> URL { root.appendingPathComponent(id + ".json") }
    private func deletionURL(_ id: String) -> URL { root.appendingPathComponent(id + ".deleted") }

    func wasDeleted(_ id: String, digest: String) -> Bool {
        (try? String(contentsOf: deletionURL(id), encoding: .utf8)) == digest
    }

    func markDeleted(_ note: Note) throws {
        guard Self.validID(note.id) else { throw StickError.file }
        // Remember the digest in case the device retries an import after a lost USB acknowledgement.
        try durableWrite(Data(note.sha256.utf8), to: deletionURL(note.id))
    }

    func removeDeletedFiles(_ id: String) throws {
        for file in [audioURL(id), metadataURL(id)] {
            do { try FileManager.default.removeItem(at: file) }
            catch CocoaError.fileNoSuchFile { }
        }
    }

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    func restore() throws -> [Note] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url),
                      let note = try? JSONDecoder().decode(Note.self, from: data),
                      Self.validID(note.id), url.deletingPathExtension().lastPathComponent == note.id else { return nil }
                if wasDeleted(note.id, digest: note.sha256) {
                    try? removeDeletedFiles(note.id)
                    return nil
                }
                return FileManager.default.fileExists(atPath: audioURL(note.id).path) ? note : nil
            }
            .sorted { $0.date > $1.date }
    }

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    func existing(_ item: USBResponse.Item, digest: String) -> Note? {
        guard Self.validID(item.id),
              let json = try? Data(contentsOf: metadataURL(item.id)),
              let note = try? JSONDecoder().decode(Note.self, from: json),
              note.id == item.id, note.bytes == item.bytes, note.sha256 == digest,
              (note.kind ?? .diary) == (item.kind ?? .diary),
              let audio = try? Data(contentsOf: audioURL(item.id)), audio.count == item.bytes,
              Self.digest(audio) == digest else { return nil }
        return note
    }

    func importAudio(_ audio: Data, item: USBResponse.Item, digest: String, serverHost: String? = nil) throws -> Note {
        guard Self.validID(item.id), audio.count == item.bytes, Self.digest(audio) == digest,
              audio.prefix(4).elementsEqual("OggS".utf8) else { throw StickError.file }
        let recorded = item.time >= 1_700_000_000
        var note = Note(id: item.id, date: recorded ? Date(timeIntervalSince1970: item.time) : Date(),
                        dateIsImport: !recorded, bytes: audio.count, sha256: digest, kind: item.kind, serverHost: serverHost)
        if note.isDiarynchy { note.diarynchyUSBPending = true }
        try durableWrite(audio, to: audioURL(note.id))
        try save(note)
        return note
    }

    func save(_ note: Note) throws {
        try durableWrite(JSONEncoder().encode(note), to: metadataURL(note.id))
    }

    private func durableWrite(_ data: Data, to url: URL) throws {
        let temporary = root.appendingPathComponent("." + UUID().uuidString + ".part")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw StickError.file }
        defer { unlink(temporary.path) }
        do {
            defer { close(fd) }
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count > 0 { offset += count }
                    else if count == 0 || errno != EINTR { throw StickError.file }
                }
            }
            guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw StickError.file }
        }
        guard rename(temporary.path, url.path) == 0 else { throw StickError.file }
        let directory = open(root.path, O_RDONLY)
        guard directory >= 0 else { throw StickError.file }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw StickError.file }
    }
}

@MainActor
final class LibraryModel: ObservableObject {
    @Published var notes: [Note] = []
    @Published var selected: String?
    private static let diagnostics = Logger(subsystem: "com.sticks3.voice", category: "USB")
    @Published var connection = tr("Connect StickS3 via USB", "Подключите StickS3 по USB") {
        didSet {
            if connection != oldValue { Self.diagnostics.info("USB status: \(self.connection, privacy: .public)") }
        }
    }
    @Published var transfer: Double?
    @Published var processing: String?
    @Published var processingLabel = ""
    @Published var issue: String?
    @Published var paired = false
    @Published var canPair = false
    @Published var pairing = false
    @Published var deviceConfig: USBResponse? {
        didSet {
            guard let status = deviceConfig, status.wifiStage != oldValue?.wifiStage ||
                status.macBluetooth != oldValue?.macBluetooth || status.networks?.count != oldValue?.networks?.count else { return }
            let count = status.networks?.count ?? 0
            let bluetooth = status.macBluetooth == "connected"
            Self.diagnostics.notice("Device radios: profiles=\(count) Wi-Fi=\(status.wifiMessage, privacy: .public) BLE ready=\(bluetooth)")
        }
    }
    @Published var settingsMessage = ""
    @Published var serviceMessage = ""
    @Published private(set) var gatewayMessage = ""
    @Published private(set) var gatewayHost: String?
    @Published private(set) var gatewayLoaded = false
    @Published private(set) var pendingCredentials: Set<CredentialAccount> = []
    @Published private var gatewaySettings = GatewaySettings()
    var gatewayInput: GatewayProfile? { gatewaySettings.visible }
    private var gateway: GatewayClient?
    @Published var speakerMessage = ""
    @Published var transcriptionCheck = tr("Not tested", "Ещё не проверено")
    @Published var summaryCheck = tr("Not tested", "Ещё не проверено")
    @Published var openAIDiagnostic: APIDiagnostic?
    @Published var hasOpenAIKey = false
    @Published private(set) var hasTodoistToken = false
    @Published private(set) var todoistMessage = ""
    @Published private(set) var hasDiarynchyToken = false
    @Published private(set) var diarynchyMessage = ""
    @Published private(set) var diarynchyDeviceConfigured = false
    private var webhook: DiarynchyClient?
    @Published var firmwareVersion: String?
    @Published var needsWebhookUpdate = false
    @Published var flashing = false
    @Published var firmwareTask: Task<Void, Never>?
    @Published var firmwareStatus = ""
    @Published var waitingForFirmware = false
    @Published var showSetup = false

    private var synchronizing = false

    func pauseUSB() async throws {
        guard !writingSettings, !flashing, !synchronizing || transfer == nil else { throw StickError.device("busy") }
        flashing = true
        while synchronizing { try? await Task.sleep(for: .milliseconds(100)) }
        await serial.suspend(true)
        await offline()
    }

    func resumeUSB() async {
        await serial.suspend(false)
        flashing = false
    }
    private var diarynchyDevicePath: String?
    private var todoistToken = ""
    private var todoistAccount: String?
    let serial = StickSerial()
    let cherry = CherryAutomation()
    let sos = SOSAutomation()
    let macRemote = MacRemote()
    private var store: NoteStore?
    private var host = ""
    private var macKey = ""
    private var usbTask: Task<Void, Never>?
    private var processTask: Task<Void, Never>?
    private var writingSettings = false
    private var clockSet = false

    func start() {
        guard usbTask == nil else { return }
        do {
            let storage = try NoteStore()
            store = storage
            notes = try storage.restore()
            if selected == nil { selected = notes.first(where: { ($0.kind ?? .diary) == .diary })?.id ?? notes.first?.id }
        } catch { issue = error.localizedDescription }
        usbTask = Task {
            do {
                let credentials = try await Secrets.shared.load()
                host = credentials[.pairing] ?? ""
                macKey = credentials[.openAI] ?? ""
                hasOpenAIKey = !macKey.isEmpty
                todoistToken = credentials[.todoist] ?? ""
                hasTodoistToken = !todoistToken.isEmpty
                webhook = DiarynchyClient.stored(credentials[.diarynchy])
                hasDiarynchyToken = webhook != nil
                let existingInstallation = await Secrets.shared.existingInstallation
                if !UserDefaults.standard.bool(forKey: "setup.shown") {
                    UserDefaults.standard.set(true, forKey: "setup.shown")
                    showSetup = notes.isEmpty && !hasOpenAIKey && !hasTodoistToken &&
                        credentials[.gateway] == nil && credentials[.diarynchy] == nil && !existingInstallation
                }
                pendingCredentials = credentials.pending
                do { try applyGatewaySettings(credentials[.gateway]) }
                catch { gatewayMessage = error.localizedDescription }
            } catch { showKeychainError(error) }
            gatewayLoaded = true
            while !Task.isCancelled {
                kickQueue()
                if !writingSettings && !flashing { await synchronize() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func showKeychainError(_ error: Error) {
        issue = error.localizedDescription
        gatewayMessage = error.localizedDescription
        connection = tr("Allow Keychain access", "Откройте доступ к Связке ключей")
        Self.diagnostics.error("Credential initialization failed: \(error.localizedDescription, privacy: .public)")
    }

    private func applyGatewaySettings(_ value: String?) throws {
        guard let value else { return }
        gatewaySettings = try GatewaySettings.decode(Data(value.utf8))
        if let active = gatewaySettings.active {
            gateway = try GatewayClient(active)
            gatewayHost = active.host
        }
        if gatewaySettings.draft != nil {
            gatewayMessage = tr("Saved. Test the connection.", "Данные сохранены. Проверьте подключение.")
        }
    }

    func restoreGatewayCredentials() async {
        guard !writingSettings else { return }
        writingSettings = true
        defer { writingSettings = false }
        do {
            let stored = try await Secrets.shared.restore(.gateway)
            pendingCredentials.remove(.gateway)
            gatewayMessage = stored == nil ? tr("No server settings saved.", "Сохранённые настройки сервера отсутствуют.") : tr("Server settings restored.", "Настройки сервера восстановлены.")
            try applyGatewaySettings(stored)
        } catch { gatewayMessage = error.localizedDescription }
    }

    private func offline() async {
        cherry.receive(nil)
        await serial.end()
        firmwareVersion = nil
        needsWebhookUpdate = false
        paired = false
        canPair = false
        pairing = false
        deviceConfig = nil
        diarynchyDeviceConfigured = false
        diarynchyDevicePath = nil
        clockSet = false
        transfer = nil
        connection = tr("Connect StickS3 via USB", "Подключите StickS3 по USB")
    }

    private func synchronize() async {
        synchronizing = true
        defer { synchronizing = false }
        let ports = StickSerial.ports()
        guard ports.count == 1, let path = ports.first else { await offline(); return }
        guard !host.isEmpty else { return }
        do {
            if path != diarynchyDevicePath {
                cherry.receive(nil)
                diarynchyDevicePath = path
                diarynchyDeviceConfigured = false
            }
            try await serial.connect(path)
            let hello = try await serial.request("hello", host: host)
            guard hello.device == "StickS3 Voice", hello.version == 1 else { throw StickError.protocolError }
            firmwareVersion = hello.firmwareVersion ?? "Legacy"
            needsWebhookUpdate = hello.supportsWebhookURL != true
            paired = hello.paired == true
            canPair = hello.hasPairing == false
            pairing = hello.pairPending == true
            if !paired {
                cherry.receive(nil)
                diarynchyDeviceConfigured = false
                clockSet = false
                connection = pairing ? tr("Press A on StickS3 to confirm", "Подтвердите кнопкой A на StickS3") :
                    canPair ? tr("Ready to pair", "StickS3 готов к сопряжению") : tr("StickS3 paired to another Mac", "StickS3 сопряжён с другим Mac")
                return
            }
            connection = tr("StickS3 connected", "StickS3 подключён")
            let status = try await serial.request("status", host: host)
            deviceConfig = status
            cherry.receive(status.cherryFocus, session: status.cherrySession, phase: status.cherryPhase)
            sos.receive(status.sosRequest)
            if !clockSet {
                _ = try await serial.request("time", host: host, integers: ["epoch": Int(Date().timeIntervalSince1970)])
                clockSet = true
            }
            let supportsDiarynchy = hello.supportsDiarynchy == true
            let list = try await serial.request("list", host: host, flags: [
                "includeTodoist": true, "includeServer": true, "includeDiarynchy": supportsDiarynchy
            ])
            if hello.supportsWebhookURL == true, !diarynchyDeviceConfigured {
                if let client = webhook {
                    _ = try await serial.request("diarynchy_config", host: host,
                        fields: ["url": client.endpoint.absoluteString, "token": client.token])
                    diarynchyDeviceConfigured = webhook?.endpoint == client.endpoint && webhook?.token == client.token
                } else if UserDefaults.standard.bool(forKey: "webhook.clear") {
                    _ = try await serial.request("diarynchy_config", host: host, flags: ["clear": true])
                    UserDefaults.standard.removeObject(forKey: "webhook.clear")
                    diarynchyMessage = tr("Diarynchy disconnected.", "Diarynchy отключён.")
                }
            }
            guard let store else { return }
            if let item = list.notes?.first {
                connection = tr("Importing · \(list.notes?.count ?? 1) queued", "Импорт · \(list.notes?.count ?? 1) в очереди")
                try await importNote(item, store: store)
            } else if supportsDiarynchy,
                      let pending = notes.last(where: { $0.isDiarynchy && $0.diarynchyUSBPending == true }) {
                let item = USBResponse.Item(id: pending.id, bytes: pending.bytes, time: 0, kind: .diarynchy)
                if store.existing(item, digest: pending.sha256) != nil {
                    try await commitDiarynchy(pending, store: store)
                }
            } else { return }
            issue = nil
        } catch StickError.device("busy") {
            connection = tr("StickS3 busy", "StickS3 занят")
        } catch StickError.timeout {
            await offline()
            connection = tr("Waiting for StickS3 Voice firmware", "Ожидание прошивки StickS3 Voice")
        } catch StickError.disconnected {
            await offline()
        } catch {
            issue = error.localizedDescription
            cherry.receive(nil)
            await serial.end()
            clockSet = false
            diarynchyDeviceConfigured = false
        }
        transfer = nil
    }

    private func importNote(_ item: USBResponse.Item, store: NoteStore) async throws {
        guard NoteStore.validID(item.id), item.bytes > 0, item.bytes <= 4 * 1024 * 1024 else { throw StickError.protocolError }
        var address = ["id": item.id]
        if let kind = item.kind, kind != .diary { address["kind"] = kind.rawValue }
        let serverFlags = ["includeServer": true, "server": item.server == true]
        let assignedHost = item.server == true ? deviceConfig?.serverHost : nil
        if item.server == true && assignedHost == nil { throw StickError.protocolError }
        let metadata = try await serial.request("metadata", host: host, fields: address, flags: serverFlags)
        guard let digest = metadata.sha256, digest.utf8.count == 64 else { throw StickError.protocolError }
        var commit = address
        commit["sha256"] = digest
        if store.wasDeleted(item.id, digest: digest) {
            _ = try await serial.request("commit", host: host, fields: commit, flags: serverFlags)
            return
        }
        var note: Note
        if let existing = store.existing(item, digest: digest) {
            note = existing
        } else {
            var bytes = Data()
            bytes.reserveCapacity(item.bytes)
            while bytes.count < item.bytes {
                let chunk = try await serial.request("chunk", host: host, fields: address,
                                                     integers: ["offset": bytes.count])
                guard chunk.offset == bytes.count, let text = chunk.data,
                      let data = Data(base64Encoded: text), !data.isEmpty, data.count <= 1536,
                      bytes.count + data.count <= item.bytes else { throw StickError.protocolError }
                bytes.append(data)
                transfer = Double(bytes.count) / Double(item.bytes)
            }
            if store.wasDeleted(item.id, digest: digest) {
                _ = try await serial.request("commit", host: host, fields: commit, flags: serverFlags)
                return
            }
            note = try store.importAudio(bytes, item: item, digest: digest, serverHost: assignedHost)
        }
        if note.serverHost == nil, let assignedHost {
            note.serverHost = assignedHost
            note.failure = nil
            try store.save(note)
        }
        replace(note)
        if note.isDiarynchy {
            try await commitDiarynchy(note, store: store)
        } else {
            _ = try await serial.request("commit", host: host, fields: commit, flags: serverFlags)
        }
        kickQueue()
    }

    private func commitDiarynchy(_ note: Note, store: NoteStore) async throws {
        _ = try await serial.request("commit", host: host, fields: [
            "id": note.id, "kind": RecordingKind.diarynchy.rawValue, "sha256": note.sha256
        ])
        guard var current = notes.first(where: { $0.id == note.id }), current.diarynchyUSBPending == true else { return }
        current.diarynchyUSBPending = nil
        try store.save(current)
        replace(current)
        kickQueue()
    }

    private func replace(_ note: Note) {
        if let index = notes.firstIndex(where: { $0.id == note.id }) { notes[index] = note }
        else { notes.append(note); notes.sort { $0.date > $1.date } }
        if selected == nil { selected = note.id }
    }

    func pair() {
        Task {
            do {
                _ = try await serial.request("pair", host: host)
                pairing = true
                connection = tr("Press A on StickS3 to confirm", "Подтвердите кнопкой A на StickS3")
            } catch { issue = error.localizedDescription }
        }
    }

    func configure(networks: [WiFiEdit], location: WeatherCity?, key: String, brightness: Int,
                   volume: Int, voiceVolume: Int, tones: Bool) async -> Bool {
        writingSettings = true
        defer { writingSettings = false }
        do {
            let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
            var fields: [String: String] = [:]
            if !key.isEmpty {
                guard OpenAIClient.validKey(key) else { throw StickError.device("invalid_settings") }
                fields["openAIKey"] = key
            }
            let options = DeviceOptions(networks: networks, location: location)
            _ = try await serial.request("config", host: host, fields: fields,
                                         integers: ["brightness": brightness, "volume": volume, "voiceVolume": voiceVolume],
                                         flags: ["tones": tones],
                                         options: options)
            guard let status = try? await serial.request("status", host: host),
                  options.matchesNetworks(status.networks) else {
                settingsMessage = tr("Could not verify the network list. Reconnect and check it.", "Не удалось подтвердить список сетей. Переподключите StickS3 и проверьте список.")
                return false
            }
            deviceConfig = status
            settingsMessage = tr("Saved on StickS3.", "Сохранено на StickS3.")
            return true
        } catch {
            settingsMessage = error.localizedDescription
            return false
        }
    }

    private func saveGatewaySettings(_ settings: GatewaySettings) async throws {
        let encoded = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        try await Secrets.shared.set(.gateway, encoded)
        pendingCredentials.remove(.gateway)
        gatewaySettings = settings
    }

    func configureGateway(hostname: String, ca: String, macToken: String, deviceToken: String) async -> Bool {
        guard !writingSettings else { return false }
        writingSettings = true
        defer { writingSettings = false }
        do {
            let profile = try gatewaySettings.candidate(hostname: hostname, ca: ca, macToken: macToken,
                                                        deviceToken: deviceToken)
            try await saveGatewaySettings(.init(active: gatewaySettings.active, draft: profile))
            gatewayMessage = tr("Checking Mac token…", "Проверяю токен Mac…")
            let client = try GatewayClient(profile)
            do {
                try await client.check(role: "mac")
            } catch GatewayError.credentials {
                gatewayMessage = tr("Server rejected the Mac token. Use the mac enrollment token.", "Сервер отклонил токен приложения Mac. Проверьте, что вставили результат enroll mac.")
                return false
            }
            if let device = profile.deviceToken {
                gatewayMessage = tr("Checking StickS3 token…", "Проверяю токен StickS3…")
                do {
                    try await client.check(role: "device", token: device)
                } catch GatewayError.credentials {
                    gatewayMessage = tr("Server rejected the StickS3 token. Use the device enrollment token.", "Сервер отклонил токен StickS3. Проверьте, что вставили результат enroll device.")
                    return false
                }
            }
            try await saveGatewaySettings(.init(active: profile))
            gateway = client
            gatewayHost = profile.host
            kickQueue()
            guard paired, deviceConfig?.supportsServer == true else {
                gatewayMessage = tr("Server saved on Mac. Connect StickS3 via USB and retry.", "Сервер сохранён на Mac. Подключите StickS3 по USB и повторите проверку.")
                return true
            }
            guard deviceConfig?.serverHost.map({ $0 == profile.host }) ?? true else {
                gatewayMessage = tr("A different server is saved on StickS3.", "На StickS3 сохранён другой адрес сервера.")
                return false
            }
            guard let device = profile.deviceToken else {
                gatewayMessage = tr("Server configured on Mac. Enter the device token to configure StickS3.", "Сервер настроен на Mac. Для настройки StickS3 введите его токен.")
                return true
            }
            gatewayMessage = tr("Sending settings over USB…", "Передаю настройки на StickS3 по USB…")
            let deadline = ContinuousClock.now + .seconds(8)
            while true {
                do {
                    _ = try await serial.request("server_config", host: host, fields: [
                        "serverHost": profile.host, "serverCA": profile.ca, "serverToken": device,
                    ])
                    break
                } catch StickError.device("busy") where ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
            deviceConfig = try? await serial.request("status", host: host)
            gatewayMessage = tr("Server configured on Mac and StickS3.", "Сервер настроен на Mac и StickS3.")
            return true
        } catch StickError.device("busy") {
            gatewayMessage = tr("Press B to return to the menu and try again.", "Вернитесь в меню на StickS3 кнопкой B и повторите настройку.")
            return false
        } catch {
            gatewayMessage = error.localizedDescription
            return false
        }
    }

    func checkDeviceConnection() async {
        writingSettings = true
        defer { writingSettings = false }
        do {
            settingsMessage = deviceConfig?.serverHost == nil ? tr("Checking Wi-Fi and OpenAI…", "Проверяю Wi-Fi и OpenAI…") : tr("Checking Wi-Fi and server…", "Проверяю Wi-Fi и сервер…")
            _ = try await serial.request("wifi", host: host)
            let deadline = ContinuousClock.now + .seconds(140)
            repeat {
                try await Task.sleep(for: .milliseconds(750))
                let status = try await serial.request("status", host: host)
                deviceConfig = status
                if status.checking == true || status.wifi == "connecting" { continue }
                settingsMessage = switch status.wifi {
                case "connected": status.serverHost == nil ? tr("Wi-Fi and OpenAI available.", "Wi-Fi и OpenAI доступны.") : tr("Wi-Fi and server available.", "Wi-Fi и сервер доступны.")
                case "wifi_connect": tr("Check Wi-Fi name and password.", "Проверьте SSID и пароль Wi-Fi.")
                case "configure": tr("Enter Wi-Fi settings and a TinyAI key.", "Заполните настройки Wi-Fi и ключ TinyAI.")
                default: status.serverHost != nil ? tr("StickS3 could not connect to the server.", "StickS3 не смог подключиться к серверу.") :
                    (status.api?.errorDescription ?? tr("StickS3 could not connect to OpenAI.", "StickS3 не смог подключиться к OpenAI."))
                }
                return
            } while ContinuousClock.now < deadline
            settingsMessage = tr("Connection test timed out.", "Проверка подключения превысила время ожидания.")
        } catch { settingsMessage = error.localizedDescription }
    }

    func testSpeaker(voice: Bool) async {
        guard paired, !writingSettings else { return }
        writingSettings = true
        defer { writingSettings = false }
        speakerMessage = voice ? tr("Starting TinyAI voice…", "Запускаю голос TinyAI…") : tr("Playing test alert…", "Запускаю сигнал на StickS3…")
        do {
            _ = try await serial.request(voice ? "voice" : "speaker", host: host)
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                try await Task.sleep(for: .milliseconds(250))
                let status = try await serial.request("status", host: host)
                switch status.speakerTest {
                case "done":
                    speakerMessage = voice ? tr("Voice test complete.", "StickS3 завершил воспроизведение фразы.")
                        : tr("Alert test complete.", "StickS3 завершил воспроизведение сигнала.")
                    return
                case "failed":
                    speakerMessage = tr("Audio playback failed.", "StickS3 не смог запустить звук.")
                    return
                default: break
                }
            } while ContinuousClock.now < deadline
            speakerMessage = tr("Device did not confirm test completion.", "StickS3 не подтвердил завершение проверки.")
        } catch { speakerMessage = error.localizedDescription }
    }

    func configureOpenAI(key: String) async {
        let entered = key.trimmingCharacters(in: .whitespacesAndNewlines)
        openAIDiagnostic = nil
        serviceMessage = ""
        summaryCheck = tr("Not tested", "Ещё не проверено")
        if entered.isEmpty && pendingCredentials.contains(.openAI) {
            do {
                macKey = try await Secrets.shared.restore(.openAI) ?? ""
                hasOpenAIKey = !macKey.isEmpty
                pendingCredentials.remove(.openAI)
            } catch {
                serviceMessage = error.localizedDescription
                return
            }
        }
        let key = entered.isEmpty ? macKey : entered
        guard OpenAIClient.validKey(key) else {
            transcriptionCheck = tr("Enter an OpenAI key.", "Введите ключ OpenAI.")
            return
        }
        let client = OpenAIClient(key: key)
        transcriptionCheck = tr("Checking…", "Проверяю…")
        do {
            let probe = try await client.check()
            transcriptionCheck = tr("Ready · \(probe.model)", "Готово · \(probe.model)")
            try await Secrets.shared.set(.openAI, key)
            pendingCredentials.remove(.openAI)
            macKey = key
            hasOpenAIKey = true
            serviceMessage = tr("Key saved in Keychain.", "Ключ сохранён в Связке ключей.")
            summaryCheck = tr("Checking…", "Проверяю…")
            do {
                _ = try await client.summarize(probe.text.isEmpty ? tr("This is a StickS3 test note.", "Это тест заметки StickS3.") : probe.text)
                summaryCheck = tr("Ready · gpt-5.4-mini", "Готово · gpt-5.4-mini")
            } catch {
                summaryCheck = error.localizedDescription
                openAIDiagnostic = error as? APIDiagnostic
            }
            kickQueue()
        } catch {
            if let detail = error as? APIDiagnostic {
                transcriptionCheck = detail.localizedDescription
                openAIDiagnostic = detail
            } else {
                serviceMessage = error.localizedDescription
                if transcriptionCheck == tr("Checking…", "Проверяю…") { transcriptionCheck = tr("Test failed", "Проверка завершилась ошибкой") }
            }
        }
    }

    func configureTodoist(token: String) async -> Bool {
        let entered = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if entered.isEmpty && pendingCredentials.contains(.todoist) {
            do {
                todoistToken = try await Secrets.shared.restore(.todoist) ?? ""
                hasTodoistToken = !todoistToken.isEmpty
                pendingCredentials.remove(.todoist)
            } catch {
                todoistMessage = error.localizedDescription
                return false
            }
        }
        let candidate = entered.isEmpty ? todoistToken : entered
        guard !candidate.isEmpty, !candidate.contains(where: \.isWhitespace) else {
            todoistMessage = tr("Enter a personal Todoist token.", "Введите персональный токен Todoist.")
            return false
        }
        do {
            todoistMessage = tr("Checking connection…", "Проверяю подключение…")
            let account = try await TodoistClient(token: candidate).accountID()
            try await Secrets.shared.set(.todoist, candidate)
            pendingCredentials.remove(.todoist)
            todoistToken = candidate
            todoistAccount = account
            hasTodoistToken = true
            todoistMessage = tr("Todoist connected.", "Todoist подключён.")
            kickQueue()
            return true
        } catch {
            todoistMessage = error.localizedDescription
            return false
        }
    }

    func configureDiarynchy(url: String, token: String, clear: Bool = false, test: Bool = false) async -> Bool {
        let client = DiarynchyClient.validated(url.trimmingCharacters(in: .whitespacesAndNewlines),
                                              token: token.trimmingCharacters(in: .whitespacesAndNewlines))
        guard clear || client != nil else {
            diarynchyMessage = tr("Enter the HTTPS URL and Diarynchy token.", "Укажите HTTPS-адрес и токен Diarynchy.")
            return false
        }
        do {
            if test, let client {
                guard let sample = Bundle.main.url(forResource: "webhook-test", withExtension: "ogg") else { throw StickError.file }
                try await client.send(Data(contentsOf: sample))
                diarynchyMessage = tr("Sample sent.", "Тестовая запись отправлена.")
                return true
            }
            try await Secrets.shared.set(.diarynchy, client.map { $0.endpoint.absoluteString + "\n" + $0.token } ?? "")
            UserDefaults.standard.set(clear, forKey: "webhook.clear")
            webhook = client
            hasDiarynchyToken = client != nil
            diarynchyDeviceConfigured = false
            diarynchyMessage = clear ? tr("Disabled on Mac. Connect StickS3 to remove its settings.", "На Mac отключено. Подключите StickS3 для удаления настроек.") : ""
            kickQueue()
            return true
        } catch {
            diarynchyMessage = error.localizedDescription
            return false
        }
    }

    func delete(_ note: Note, selecting next: String?) {
        guard let store, notes.contains(where: { $0.id == note.id }) else { return }
        do { try store.markDeleted(note) }
        catch {
            guard store.wasDeleted(note.id, digest: note.sha256) else {
                issue = tr("Could not delete note. \(error.localizedDescription)", "Не удалось удалить заметку. \(error.localizedDescription)")
                return
            }
        }

        if processing == note.id { processTask?.cancel() }
        notes.removeAll { $0.id == note.id }
        if selected == note.id { selected = next }
        do {
            try store.removeDeletedFiles(note.id)
            issue = nil
        } catch { issue = tr("Could not remove note files. \(error.localizedDescription)", "Не удалось очистить файлы удалённой заметки. \(error.localizedDescription)") }
    }

    func retry(_ note: Note, viaServer: Bool = false) {
        guard var pending = notes.first(where: { $0.id == note.id }), processing != note.id else { return }
        guard pending.diarynchySentAt == nil, pending.diarynchyUSBPending != true else { return }
        do {
            if viaServer, !pending.isTodoist, !pending.isDiarynchy, pending.serverHost == nil, let gatewayHost {
                pending.serverHost = gatewayHost
            }
            pending.failure = nil
            pending.todoistRetryAt = nil
            pending.serverRetryAt = nil
            pending.diarynchyRetryAt = nil
            pending.diarynchyAttempts = nil
            try store?.save(pending)
            replace(pending)
            kickQueue()
        } catch { issue = error.localizedDescription }
    }

    private func pendingNote(at date: Date = Date()) -> Note? {
        notes.last { note in
            if note.isDiarynchy {
                return hasDiarynchyToken && note.diarynchyUSBPending != true && note.diarynchySentAt == nil &&
                    (note.diarynchyRetryAt.map { $0 <= date } ?? true)
            }
            if let server = note.serverHost {
                return gatewayHost == server && note.failure == nil &&
                    (note.serverRetryAt.map { $0 <= date } ?? true) &&
                    (note.isTodoist ? !note.taskSent && note.todoistHasNoTask != true : note.points == nil)
            }
            if !note.isTodoist { return hasOpenAIKey && note.points == nil && note.failure == nil }
            guard hasTodoistToken, note.todoist?.sentAt == nil, note.todoistHasNoTask != true,
                  note.todoist != nil || hasOpenAIKey else { return false }
            return note.todoistRetryAt.map { $0 <= date } ?? (note.failure == nil)
        }
    }

    private func kickQueue() {
        guard processTask == nil, let store, pendingNote() != nil else { return }
        processTask = Task {
            defer {
                processing = nil
                processingLabel = ""
                processTask = nil
                if Task.isCancelled { kickQueue() }
            }
            while !Task.isCancelled, var note = pendingNote() {
                processing = note.id
                if note.isDiarynchy {
                    await deliverDiarynchy(note, store: store)
                    continue
                }
                let openAI = OpenAIClient(key: macKey)
                do {
                    if note.serverHost != nil {
                        try await updateServerNote(&note, store: store)
                        continue
                    }
                    if note.todoist == nil && note.transcript == nil {
                        processingLabel = tr("Transcript", "Транскрипция")
                        let transcript = try await openAI.transcript(Data(contentsOf: store.audioURL(note.id)))
                        try Task.checkCancellation()
                        note.transcript = transcript
                        try store.save(note)
                        replace(note)
                    }
                    if note.isTodoist {
                        try await deliverTodoist(&note, openAI: openAI, store: store)
                        try Task.checkCancellation()
                    } else {
                        processingLabel = tr("Summarizing", "Составление тезисов")
                        let transcript = note.transcript ?? ""
                        if transcript.isEmpty {
                            note.title = tr("No speech detected", "Речь не распознана")
                            note.points = []
                        } else {
                            let summary = try await openAI.summarize(transcript)
                            try Task.checkCancellation()
                            note.title = summary.title
                            note.points = summary.points
                        }
                    }
                    note.failure = nil
                    note.todoistRetryAt = nil
                    try store.save(note)
                    replace(note)
                } catch {
                    guard !Task.isCancelled else { return }
                    note.failure = error.localizedDescription
                    note.todoistRetryAt = nil
                    if note.serverHost != nil, let gatewayError = error as? GatewayError {
                        if gatewayError.retryable {
                            note.failure = nil
                            note.serverRetryAt = Date().addingTimeInterval(20)
                        }
                        if gatewayError == .failed || gatewayError == .expired {
                            note.serverTerminal = true
                        }
                    }
                    if case let TodoistError.temporary(retry) = error {
                        let attempt = min((note.todoist?.attempts ?? 0) + 1, 6)
                        note.todoist?.attempts = attempt
                        let delay = max(5 * pow(2, Double(attempt - 1)), retry ?? 0)
                        note.todoistRetryAt = Date().addingTimeInterval(delay)
                    }
                    do { try store.save(note) }
                    catch {
                        note.todoistRetryAt = nil
                        issue = error.localizedDescription
                    }
                    replace(note)
                }
            }
        }
    }

    private func deliverDiarynchy(_ pending: Note, store: NoteStore) async {
        var note = pending
        processingLabel = tr("Sending to Diarynchy", "Отправка в Diarynchy")
        do {
            let audio = try Data(contentsOf: store.audioURL(note.id))
            guard NoteStore.digest(audio) == note.sha256 else { throw StickError.file }
            guard let webhook else { return }
            try await webhook.send(audio)
            try Task.checkCancellation()
            note.diarynchySentAt = Date()
            note.diarynchyRetryAt = nil
            note.diarynchyAttempts = nil
            note.failure = nil
        } catch {
            guard !Task.isCancelled else { return }
            note.failure = error.localizedDescription
            let delays: [TimeInterval] = [15, 30, 60, 120, 300]
            let attempt = min(max(note.diarynchyAttempts ?? 0, 0), delays.count - 1)
            note.diarynchyRetryAt = Date().addingTimeInterval(delays[attempt])
            note.diarynchyAttempts = attempt + 1
        }
        do { try store.save(note) }
        catch { issue = error.localizedDescription }
        replace(note)
    }

    private func updateServerNote(_ note: inout Note, store: NoteStore) async throws {
        guard let gateway else { throw GatewayError.settings }
        processingLabel = tr("Fetching server result", "Получение результата с сервера")
        let result = try await gateway.recording(id: note.id, kind: note.kind ?? .diary, digest: note.sha256,
                                                 audioURL: store.audioURL(note.id))
        try Task.checkCancellation()
        switch result.state {
        case "pending": note.serverRetryAt = Date().addingTimeInterval(5)
        case "expired": throw GatewayError.expired
        case "failed": throw GatewayError.failed
        case "done":
            note.serverRetryAt = nil
            note.transcript = result.transcript ?? ""
            if note.isTodoist {
                guard result.noTask == true || result.sent == true else { throw GatewayError.response }
                note.todoistHasNoTask = result.noTask
                note.serverTaskSent = result.sent
                note.serverTaskID = result.taskID
                note.serverTaskDescription = result.description
                if let title = result.title, !title.isEmpty { note.title = title }
            } else {
                note.points = result.points ?? []
                note.title = note.transcript?.isEmpty == true ? tr("No speech detected", "Речь не распознана") : result.title
            }
        default: throw GatewayError.response
        }
        try store.save(note)
        replace(note)
    }

    private func deliverTodoist(_ note: inout Note, openAI: OpenAIClient, store: NoteStore) async throws {
        if note.todoist == nil {
            let transcript = note.transcript ?? ""
            if transcript.isEmpty {
                note.todoistHasNoTask = true
                return
            }
            processingLabel = tr("Recognizing task", "Распознавание задачи")
            let draft = try await openAI.todoistDraft(transcript)
            try Task.checkCancellation()
            guard let content = draft.taskContent else {
                note.todoistHasNoTask = true
                return
            }
            note.title = content
            note.todoist = TodoistDelivery(content: content, description: draft.description,
                                           commandID: UUID(), temporaryID: UUID())
            try store.save(note)
            replace(note)
        }
        guard var delivery = note.todoist else { return }
        processingLabel = tr("Sending to Todoist", "Отправка в Todoist")
        let token = todoistToken
        let client = TodoistClient(token: token)
        let account: String
        if let verified = todoistAccount {
            account = verified
        } else {
            account = try await client.accountID()
            try Task.checkCancellation()
            guard token == todoistToken else { throw TodoistError.temporary(nil) }
            todoistAccount = account
        }
        if let bound = delivery.accountID, bound != account { throw TodoistError.accountChanged }
        delivery.accountID = account
        note.todoist = delivery
        try store.save(note)
        delivery.taskID = try await client.add(delivery)
        try Task.checkCancellation()
        delivery.sentAt = Date()
        note.todoist = delivery
    }

    func decoded(_ id: String) async throws -> DecodedAudio {
        guard let url = store?.audioURL(id) else { throw StickError.file }
        return try await Task.detached(priority: .userInitiated) {
            try DecodedAudio(Data(contentsOf: url))
        }.value
    }
}
