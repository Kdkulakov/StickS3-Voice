import AppKit
import ApplicationServices
import Combine
import CoreBluetooth
import CoreGraphics
import Foundation
import IOKit
import UniformTypeIdentifiers
import UserNotifications

enum MacRemoteFrames {
    static func text(_ text: String, limit: Int) -> String {
        let cleaned = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .components(separatedBy: .controlCharacters).joined()
        var bytes = 0
        return String(cleaned.prefix { character in
            bytes += String(character).utf8.count
            return bytes <= limit
        })
    }

    static func encode<Message: Encodable>(_ message: Message) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode(message), data.count <= 512 else { return nil }
        return data
    }

    static func split(_ data: Data, maximum: Int) -> [Data] {
        let payload = min(maximum, 180) - 1
        guard payload > 0, !data.isEmpty else { return [] }
        if data.count <= payload { return [Data([4]) + data] }
        return stride(from: 0, to: data.count, by: payload).map { offset in
            let end = min(data.count, offset + payload)
            let marker: UInt8 = offset == 0 ? 1 : end == data.count ? 3 : 2
            return Data([marker]) + data[offset..<end]
        }
    }
}

enum MacRemoteAdvertisement {
    static let service = CBUUID(string: "8ee24030-bf7a-48ee-8a3c-62a3a38ae692")

    static func matches(services: [CBUUID], localName: String?, cachedName: String?) -> Bool {
        services.contains(service) || localName == "S3 Mac" ||
            (services.isEmpty && localName == nil && cachedName == "S3 Mac")
    }
}

enum ProjectorKey: UInt8 {
    case home = 0x01, back = 0x02, ok = 0x28, right = 0x4f, left = 0x50, down = 0x51, up = 0x52

    var label: String {
        switch self {
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .ok: "OK"
        case .back: tr("Back", "Назад")
        case .home: tr("Home", "Домой")
        }
    }
}

enum ProjectorConnection: UInt8 {
    case openTile = 0, pairing = 1, ready = 2, unavailable = 3, connecting = 4, reconnecting = 5, opening
}

enum MacMediaKeyboard {
    private static let mediaReport = Data([
        0x05, 0x0c, 0x09, 0x01, 0xa1, 0x01, 0x85, 0x01, 0x09, 0xcd, 0x15, 0x00,
        0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02, 0x75, 0x07, 0x81, 0x03, 0xc0,
    ])

    static func isAttached() -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &iterator)
                == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func property(_ name: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue()
            }
            if let product = property("Product") as? String, product == "StickS3" || product == "S3 Mac",
               property("Transport") as? String == "Bluetooth Low Energy",
               property("ReportDescriptor") as? Data == mediaReport { return true }
        }
        return false
    }
}

@MainActor
final class MacRemote: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate,
    @preconcurrency CBPeripheralDelegate, UNUserNotificationCenterDelegate {
    struct Candidate: Identifiable, Equatable {
        let id: UUID
        let name: String
    }

    private struct LaunchTarget: Codable {
        let path: String
        let bundleID: String
        let name: String

        init?(_ url: URL) {
            guard url.isFileURL, url.pathExtension.lowercased() == "app",
                  let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier else { return nil }
            self.path = url.path
            self.bundleID = bundleID
            name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
        }

        var url: URL? {
            let original = URL(fileURLWithPath: path, isDirectory: true)
            if Bundle(url: original)?.bundleIdentifier == bundleID { return original }
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        }
    }

    private struct Tiles: Codable { let apps: [String] }
    private enum LinkState { case connecting, verifying, clearingNotifications, subscribing, ready }
    private let serviceID = MacRemoteAdvertisement.service
    private let commandID = CBUUID(string: "8ee24031-bf7a-48ee-8a3c-62a3a38ae692")
    private let defaults: UserDefaults
    private var central: CBCentralManager?
    private var stick: CBPeripheral?
    private var channel: CBCharacteristic?
    private var linkState: LinkState?
    private var wanted: UUID?
    private var found: [UUID: CBPeripheral] = [:]
    private var searching = false
    private var searchTimeout: Task<Void, Never>?
    private var connectionTimeout: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var targets: [LaunchTarget?] = Array(repeating: nil, count: 3)
    private var pendingTiles: Data?
    private var pendingBanner: Data?
    private var frames: [Data] = []
    private var frameIndex = 0
    private var sendingBanner = false
    private var sendingCapabilities = false
    private var pendingLinkConfirmation = false
    private var supportsNativeMedia = false
    private var pendingMediaKeys = 0
    private var projectorActive = false
    private var pendingProjectorFrame: Data?
    private var intercom: IntercomPlayback?
    private var bannerTask: Task<Void, Never>?
    private var bannerProbe: Task<Void, Never>?
    private var testTitle: String?

    @Published private(set) var status = tr("Find StickS3 over Bluetooth.", "Найдите StickS3 по Bluetooth.")
    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var connected = false
    @Published private(set) var hasSavedDevice = false
    @Published private(set) var appNames: [String] = ["", "", ""]
    @Published private(set) var notices: Bool
    @Published private(set) var accessibility = AXIsProcessTrusted()
    @Published private(set) var mediaAccess = CGPreflightPostEventAccess()
    @Published private(set) var bannerStatus = ""
    @Published private(set) var commandStatus = ""
    @Published private(set) var projectorConnection: ProjectorConnection = .opening
    @Published private(set) var projectorKeyFailed = false
    @Published private(set) var lastProjectorKey: ProjectorKey?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        notices = defaults.bool(forKey: "macRemote.notices")
        if let settings = defaults.data(forKey: "macRemote.targets"),
           let saved = try? JSONDecoder().decode([LaunchTarget?].self, from: settings), saved.count == 3 {
            targets = saved
            appNames = saved.map { $0?.name ?? "" }
        }
        wanted = defaults.string(forKey: "macRemote.device").flatMap(UUID.init(uuidString:))
        hasSavedDevice = wanted != nil
        super.init()
    }

    func start() {
        if wanted != nil { startCentral() }
        refreshPermissions()
    }

    func setProjectorActive(_ active: Bool) {
        projectorActive = active
        projectorConnection = .opening
        projectorKeyFailed = false
        lastProjectorKey = nil
        pendingProjectorFrame = connected ? Data([active ? 0x87 : 0x88]) : nil
        sendNext()
    }

    func sendProjectorKey(_ key: ProjectorKey) {
        guard projectorActive, connected, projectorConnection == .ready, pendingProjectorFrame == nil else { return }
        pendingProjectorFrame = Data([0x89, key.rawValue])
        sendNext()
    }

    func stop() {
        bannerTask?.cancel()
        bannerProbe?.cancel()
        searchTimeout?.cancel()
        connectionTimeout?.cancel()
        retryTask?.cancel()
        central?.stopScan()
        if let stick { central?.cancelPeripheralConnection(stick) }
        clearLink()
        central?.delegate = nil
        central = nil
    }

    private func startCentral() {
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
    }

    func findDevices() {
        guard !connected else { return }
        if let stick {
            central?.cancelPeripheralConnection(stick)
            clearLink()
        }
        retryTask?.cancel()
        searching = true
        central?.stopScan()
        found.removeAll()
        candidates = []
        if central?.state == .unauthorized && CBManager.authorization == .allowedAlways {
            central?.delegate = nil
            central = nil
        }
        startCentral()
        if let central { centralManagerDidUpdateState(central) }
    }

    func selectDevice(_ id: UUID) {
        guard let candidate = found[id], stick == nil else { return }
        wanted = id
        connect(candidate)
    }

    func forgetDevice() {
        wanted = nil
        searching = false
        hasSavedDevice = false
        defaults.removeObject(forKey: "macRemote.device")
        retryTask?.cancel()
        searchTimeout?.cancel()
        central?.stopScan()
        if let stick { central?.cancelPeripheralConnection(stick) }
        clearLink()
        candidates = []
        found.removeAll()
        status = tr("Mac pairing removed. Open Info on StickS3 to switch Macs.", "Сопряжение на Mac сброшено. Для смены Mac откройте Info на StickS3 после перезагрузки.")
    }

    private func scan(_ central: CBCentralManager) {
        guard !central.isScanning, stick == nil, searching || wanted != nil else { return }
        status = searching ? tr("Scanning…", "Ищем StickS3…") : tr("Waiting for paired StickS3.", "Ожидаем сохранённый StickS3 по Bluetooth.")
        for device in central.retrieveConnectedPeripherals(withServices: [serviceID]) {
            foundDevice(device, name: device.name)
            if stick != nil { return }
        }
        if !searching, let wanted,
           let saved = central.retrievePeripherals(withIdentifiers: [wanted]).first {
            connect(saved, waitForPowerOn: true)
            return
        }
        central.scanForPeripherals(withServices: nil)
        if searching {
            searchTimeout?.cancel()
            searchTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, self.searching else { return }
                self.searching = false
                if self.wanted == nil { self.central?.stopScan() }
                self.status = self.candidates.isEmpty ? tr("StickS3 not found. Check power.", "StickS3 не найден. Проверьте, что он включён.") : tr("Select StickS3.", "Выберите StickS3.")
            }
        }
    }

    private func foundDevice(_ device: CBPeripheral, name: String?) {
        if device.identifier == wanted && !searching {
            connect(device, waitForPowerOn: true)
        } else if searching && found[device.identifier] == nil {
            found[device.identifier] = device
            candidates.append(Candidate(id: device.identifier, name: name ?? "StickS3"))
            status = tr("Select StickS3.", "Выберите StickS3.")
        }
    }

    private func connect(_ device: CBPeripheral, waitForPowerOn: Bool = false) {
        guard let central, stick == nil else { return }
        searching = false
        candidates = []
        found.removeAll()
        central.stopScan()
        searchTimeout?.cancel()
        retryTask?.cancel()
        stick = device
        linkState = .connecting
        device.delegate = self
        status = waitForPowerOn ? tr("Waiting for paired StickS3.", "Ожидаем сохранённый StickS3 по Bluetooth.") : tr("Connecting StickS3…", "Подключаем StickS3…")
        central.connect(device)
        if !waitForPowerOn { watchHandshake(device) }
    }

    private func watchHandshake(_ device: CBPeripheral) {
        connectionTimeout?.cancel()
        connectionTimeout = Task { [weak self, weak device] in
            try? await Task.sleep(for: .seconds(55))
            guard !Task.isCancelled, let self, let device, self.stick === device, !self.connected else { return }
            self.failLink(tr("Connection not confirmed. Check PIN.", "StickS3 не подтвердил подключение. Проверьте PIN."), device)
        }
    }

    private func clearLink() {
        connectionTimeout?.cancel()
        stick?.delegate = nil
        stick = nil
        channel = nil
        linkState = nil
        connected = false
        pendingTiles = nil
        pendingBanner = nil
        frames = []
        frameIndex = 0
        sendingBanner = false
        sendingCapabilities = false
        pendingLinkConfirmation = false
        supportsNativeMedia = false
        pendingMediaKeys = 0
        pendingProjectorFrame = nil
        projectorConnection = .opening
        projectorKeyFailed = false
        lastProjectorKey = nil
        intercom?.stop()
        intercom = nil
    }

    private func retryKnownDevice() {
        guard let saved = defaults.string(forKey: "macRemote.device").flatMap(UUID.init(uuidString:)) else {
            wanted = nil
            return
        }
        wanted = saved
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, let central = self.central, central.state == .poweredOn else { return }
            self.scan(central)
        }
    }

    private func failLink(_ message: String, _ device: CBPeripheral) {
        central?.cancelPeripheralConnection(device)
        clearLink()
        status = message
        retryKnownDevice()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard self.central === central else { return }
        switch central.state {
        case .poweredOn:
            scan(central)
        case .poweredOff, .unauthorized, .unsupported, .resetting:
            clearLink()
            candidates = []
            found.removeAll()
            status = switch central.state {
            case .poweredOff: tr("Enable Bluetooth on Mac.", "Включите Bluetooth на Mac.")
            case .unauthorized: tr("Allow Bluetooth in System Settings.", "Разрешите Bluetooth для StickS3 Voice в системных настройках.")
            case .unsupported: tr("Bluetooth LE unavailable.", "На этом Mac недоступен Bluetooth LE.")
            default: tr("Bluetooth restarting.", "Bluetooth перезапускается.")
            }
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.central === central else { return }
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []) +
            (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        guard MacRemoteAdvertisement.matches(services: services, localName: name, cachedName: peripheral.name) else { return }
        foundDevice(peripheral, name: name ?? peripheral.name)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.central === central, stick === peripheral, linkState == .connecting else { return }
        status = tr("Connecting StickS3…", "Подключаем StickS3…")
        watchHandshake(peripheral)
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard stick === peripheral else { return }
        clearLink()
        status = tr("Could not connect StickS3.", "Не удалось подключить StickS3.")
        retryKnownDevice()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard stick === peripheral else { return }
        clearLink()
        status = tr("Connection lost.", "Связь со StickS3 прервана.")
        retryKnownDevice()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard stick === peripheral else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            return failLink(tr("Mac service unavailable. Check firmware.", "На StickS3 недоступен сервис Mac. Проверьте прошивку."), peripheral)
        }
        peripheral.discoverCharacteristics([commandID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard stick === peripheral else { return }
        guard error == nil, let characteristic = service.characteristics?.first(where: { $0.uuid == commandID }) else {
            return failLink(tr("Could not open Mac control channel.", "Не удалось открыть канал управления Mac."), peripheral)
        }
        channel = characteristic
        linkState = .verifying
        status = tr("If prompted, enter the PIN shown on StickS3.", "Если macOS запросит PIN, введите код с экрана StickS3.")
        peripheral.readValue(for: characteristic)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard stick === peripheral, characteristic === channel else { return }
        if linkState == .verifying {
            guard error == nil, characteristic.value == Data([1]) else {
                return failLink(tr("Pairing not confirmed. Check PIN and saved pairing.", "StickS3 не подтвердил сопряжение. Проверьте PIN и сохранённую пару."), peripheral)
            }
            if characteristic.isNotifying {
                // Core Bluetooth can retain the local subscription after the device rebooted.
                linkState = .clearingNotifications
                peripheral.setNotifyValue(false, for: characteristic)
            } else {
                linkState = .subscribing
                peripheral.setNotifyValue(true, for: characteristic)
            }
        } else if linkState == .ready, error == nil, let data = characteristic.value, let first = data.first {
            if data.count == 1 {
                if first == 0x84 {
                    pendingLinkConfirmation = true
                    sendNext()
                } else if first == 0x85 {
                    postSystemPlayPause()
                } else {
                    perform(first)
                }
            } else if first == 0x8a, data.count == 2, projectorActive,
                      let state = ProjectorConnection(rawValue: data[data.startIndex + 1]) {
                projectorConnection = state
                projectorKeyFailed = false
                if state != .ready {
                    lastProjectorKey = nil
                    if pendingProjectorFrame?.first == 0x89 { pendingProjectorFrame = nil }
                }
            } else if (0x80...0x83).contains(first) {
                if intercom == nil { intercom = IntercomPlayback() }
                do { try intercom?.receive(data) }
                catch {
                    intercom?.stop()
                    commandStatus = tr("Intercom playback failed.", "Intercom. Не удалось воспроизвести звук на Mac.")
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard stick === peripheral, characteristic === channel else { return }
        if linkState == .clearingNotifications {
            guard error == nil, !characteristic.isNotifying else {
                return failLink(tr("Bluetooth subscription update failed.", "Не удалось обновить Bluetooth-подписку StickS3."), peripheral)
            }
            linkState = .subscribing
            peripheral.setNotifyValue(true, for: characteristic)
            return
        }
        guard linkState == .subscribing else { return }
        guard error == nil, characteristic.isNotifying else {
            return failLink(tr("Button subscription failed.", "Не удалось подписаться на кнопки StickS3."), peripheral)
        }
        finishLink(peripheral, characteristic: characteristic)
    }

    private func finishLink(_ peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        linkState = .ready
        connectionTimeout?.cancel()
        wanted = peripheral.identifier
        defaults.set(peripheral.identifier.uuidString, forKey: "macRemote.device")
        hasSavedDevice = true
        connected = true
        if projectorActive { pendingProjectorFrame = Data([0x87]) }
        status = tr("StickS3 connected via Bluetooth.", "StickS3 подключён по Bluetooth.")
        // An older StickS3 can ignore the optional audio capability and still receive tiles.
        let capability = Data([0x80])
        frames = [capability, Data([0x83]), Data([0x86])]
        frameIndex = 0
        sendingCapabilities = true
        peripheral.writeValue(capability, for: characteristic, type: .withResponse)
        sendTiles()
    }

    func chooseApp(slot: Int) {
        guard targets.indices.contains(slot) else { return }
        let panel = NSOpenPanel()
        panel.title = tr("Choose an app for this tile", "Выберите приложение для плитки")
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        panel.begin { [weak self] answer in
            guard answer == .OK, let self, let url = panel.url, let target = LaunchTarget(url) else { return }
            self.targets[slot] = target
            self.saveTiles()
        }
    }

    func removeApp(slot: Int) {
        guard targets.indices.contains(slot) else { return }
        targets[slot] = nil
        saveTiles()
    }

    private func saveTiles() {
        defaults.set(try? JSONEncoder().encode(targets), forKey: "macRemote.targets")
        appNames = targets.map { $0?.name ?? "" }
        sendTiles()
    }

    private func perform(_ action: UInt8) {
        commandStatus = ""
        if action == 4 {
            sendPlayPause()
        } else if (1...3).contains(action) {
            guard pendingTiles == nil, frames.isEmpty || sendingBanner else {
                commandStatus = tr("Tiles still updating.", "Плитки ещё обновляются.")
                return
            }
            guard let target = targets[Int(action) - 1], let url = target.url else {
                commandStatus = tr("App unavailable.", "Приложение для этой плитки недоступно.")
                return
            }
            NSWorkspace.shared.openApplication(at: url, configuration: .init()) { [weak self] _, error in
                if error != nil {
                    Task { @MainActor in self?.commandStatus = tr("Could not open “\(target.name)”.", "Не удалось открыть «\(target.name)».") }
                }
            }
        }
    }

    private func sendTiles() {
        guard connected else { return }
        pendingTiles = MacRemoteFrames.encode(Tiles(apps: appNames.map { MacRemoteFrames.text($0, limit: 36) }))
        sendNext()
    }

    private func sendBanner(_ original: MacBanner) {
        guard connected else { return }
        let banner = MacBanner(source: MacRemoteFrames.text(original.source, limit: 48),
                               title: MacRemoteFrames.text(original.title, limit: 160))
        guard !banner.title.isEmpty else { return }
        pendingBanner = MacRemoteFrames.encode(banner)
        sendNext()
    }

    private func sendNext() {
        guard frames.isEmpty, let stick, let channel, connected else { return }
        if pendingLinkConfirmation || pendingProjectorFrame != nil || pendingMediaKeys > 0 {
            let control: Data
            if pendingLinkConfirmation {
                pendingLinkConfirmation = false
                control = Data([0x84])
            } else if let projectorFrame = pendingProjectorFrame {
                pendingProjectorFrame = nil
                control = projectorFrame
            } else {
                pendingMediaKeys -= 1
                control = Data([0x85])
            }
            sendingBanner = false
            frames = [control]
            frameIndex = 0
            stick.writeValue(control, for: channel, type: .withResponse)
            return
        }
        let data: Data
        if let tiles = pendingTiles {
            data = tiles
            pendingTiles = nil
            sendingBanner = false
        } else if let banner = pendingBanner {
            data = banner
            pendingBanner = nil
            sendingBanner = true
        } else { return }
        frames = MacRemoteFrames.split(data, maximum: stick.maximumWriteValueLength(for: .withResponse))
        frameIndex = 0
        if let first = frames.first { stick.writeValue(first, for: channel, type: .withResponse) }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard stick === peripheral, characteristic === channel, frames.indices.contains(frameIndex) else { return }
        let frame = frames[frameIndex]
        let requestedMedia = frame == Data([0x85])
        if frame == Data([0x86]) { supportsNativeMedia = error == nil }
        frameIndex += 1
        if error == nil, frameIndex < frames.count, !sendingBanner || notices {
            peripheral.writeValue(frames[frameIndex], for: characteristic, type: .withResponse)
            return
        }
        if requestedMedia {
            if error == nil { commandStatus = tr("Play/Pause sent to StickS3.", "Медиаклавиша Play/Pause передана StickS3.") }
            else { postSystemPlayPause() }
        } else if frame.first == 0x87 {
            if error != nil && projectorActive { projectorConnection = .unavailable }
        } else if frame.first == 0x89 {
            if projectorActive && projectorConnection == .ready {
                projectorKeyFailed = error != nil
                lastProjectorKey = error == nil ? frame.last.flatMap(ProjectorKey.init(rawValue:)) : nil
            }
        } else if frame.first != 0x88 && error != nil && !sendingCapabilities {
            commandStatus = tr("StickS3 rejected message.", "StickS3 не принял сообщение.")
        }
        sendingCapabilities = false
        frames = []
        sendNext()
    }

    func refreshPermissions() {
        accessibility = AXIsProcessTrusted()
        mediaAccess = CGPreflightPostEventAccess()
        updateBannerMonitor()
    }

    func requestMediaAccess() {
        let opened = CherryAutomation.requestPlayPauseAccess()
        refreshPermissions()
        if !mediaAccess {
            commandStatus = opened ? tr("Allow StickS3 Voice in System Settings.", "Включите доступ для StickS3 Voice в открывшемся разделе настроек.") :
                tr("Open System Settings → Privacy & Security → Accessibility.", "Откройте Системные настройки → Конфиденциальность и безопасность → Универсальный доступ.")
        }
    }

    func sendPlayPause() {
        intercom?.stop()
        intercom = nil
        if connected && supportsNativeMedia && MacMediaKeyboard.isAttached() {
            pendingMediaKeys = min(pendingMediaKeys + 1, 4)
            sendNext()
            return
        }
        postSystemPlayPause()
    }

    private func postSystemPlayPause() {
        mediaAccess = CGPreflightPostEventAccess()
        if !mediaAccess {
            commandStatus = tr("Play/Pause needs permission.", "Play/Pause ожидает разрешения в системных настройках.")
        } else if CherryAutomation.postPlayPause() {
            commandStatus = tr("Play/Pause sent to macOS.", "Команда Play/Pause отправлена macOS.")
        } else {
            commandStatus = tr("macOS rejected Play/Pause.", "macOS не приняла Play/Pause.")
        }
    }

    func requestBannerAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        CherryAutomation.openAccessibilitySettings()
        refreshPermissions()
    }

    func setNotices(_ enabled: Bool) {
        notices = enabled
        defaults.set(enabled, forKey: "macRemote.notices")
        if !enabled {
            pendingBanner = nil
            bannerProbe?.cancel()
            testTitle = nil
        }
        refreshPermissions()
    }

    private func updateBannerMonitor() {
        guard notices, accessibility else {
            bannerTask?.cancel()
            bannerTask = nil
            bannerStatus = notices ? tr("Allow Accessibility to read banners.", "Разрешите «Универсальный доступ» для чтения баннеров.") : ""
            return
        }
        guard bannerTask == nil else { return }
        bannerStatus = tr("Waiting for a new banner.", "Ожидает новый баннер.")
        bannerTask = Task { [weak self] in
            var visible = VisibleMacBanners()
            var target: pid_t?
            while !Task.isCancelled {
                let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first?.processIdentifier
                if target != pid {
                    target = pid
                    visible.reset()
                }
                let sample: MacBannerReading.Snapshot?
                if let pid { sample = await MacBannerReading.snapshot(pid: pid) }
                else { sample = nil }
                guard !Task.isCancelled, let self else { return }
                if let sample {
                    let test = sample.banners.first { $0.title == self.testTitle }
                    if let test {
                        self.testTitle = nil
                        self.bannerStatus = tr("Test banner read.", "Тестовый баннер прочитан.")
                        self.sendBanner(test)
                    }
                    for banner in visible.update(sample.banners) {
                        guard banner != test else { continue }
                        if self.testTitle == nil, test == nil { self.bannerStatus = tr("Banner reading active.", "Чтение новых баннеров работает.") }
                        self.sendBanner(banner)
                    }
                    if sample.unreadable, sample.banners.isEmpty, self.testTitle == nil {
                        self.bannerStatus = tr("macOS hid the banner title.", "macOS скрыла заголовок баннера.")
                    }
                } else if self.testTitle == nil {
                    self.bannerStatus = tr("Cannot read Notification Center using Accessibility.", "Баннеры Центра уведомлений недоступны через «Универсальный доступ».")
                }
                try? await Task.sleep(for: .milliseconds(650))
            }
        }
    }

    func testBanner() {
        guard notices, accessibility else { return }
        bannerProbe?.cancel()
        bannerProbe = Task {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            do {
                guard try await center.requestAuthorization(options: [.alert]) else {
                    bannerStatus = tr("Allow notifications in System Settings.", "Разрешите уведомления StickS3 Voice в системных настройках.")
                    return
                }
                try Task.checkCancellation()
                let title = tr("StickS3 test \(UUID().uuidString.prefix(4))", "Проверка StickS3 \(UUID().uuidString.prefix(4))")
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = tr("Testing Mac banner capture.", "Проверка чтения баннера на Mac.")
                testTitle = title
                bannerStatus = tr("Checking for a macOS banner…", "Проверяем, появился ли баннер macOS…")
                try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                try await Task.sleep(for: .seconds(7))
                if testTitle == title {
                    testTitle = nil
                    bannerStatus = tr("Test banner not found. Check notification style and Focus.", "Тестовый баннер не прочитан. Проверьте стиль уведомлений и режим фокусирования macOS.")
                }
            } catch is CancellationError {
                return
            } catch {
                testTitle = nil
                bannerStatus = tr("Could not show the test banner.", "Не удалось показать тестовый баннер.")
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner]
    }
}
