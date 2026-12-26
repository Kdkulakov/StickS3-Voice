import AppKit
import Combine
import CoreGraphics
import Foundation
import IOKit.hidsystem
import ServiceManagement

enum YouTubeLink {
    static func url(_ text: String, allowPlaylist: Bool = true) -> URL? {
        guard let url = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased() else { return nil }
        let path = url.path.split(separator: "/")
        switch host {
        case "youtu.be":
            guard path.count == 1 else { return nil }
        case "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com":
            if path.count == 2 && (path[0] == "shorts" || path[0] == "live") { break }
            let item = ["watch": "v", "playlist": "list"][String(url.path.dropFirst())]
            guard let item, item != "list" || allowPlaylist,
                  url.queryItems?.contains(where: { $0.name == item && !($0.value ?? "").isEmpty }) == true
            else { return nil }
        default:
            return nil
        }
        return url.url
    }
}

@MainActor
final class CherryAutomation: ObservableObject {
    private enum Phase: String { case focus, rest = "break" }
    private struct Cycle {
        let id: String
        let phase: Phase
    }
    private enum Playback { case playing, pausedByCherry }
    private enum FocusTarget: Equatable { case on(String), off }

    private let defaults: UserDefaults
    private let openURL: (URL) -> Bool
    private let togglePlayback: () -> Bool
    private let runFocusShortcut: (String) async -> Bool
    @Published private(set) var enabled: Bool
    @Published private(set) var track: String
    @Published private(set) var message = ""
    @Published private(set) var failed = false
    @Published private(set) var playbackMessage = ""
    @Published private(set) var playbackFailed = false
    @Published private(set) var hasMediaAccess = CGPreflightPostEventAccess()
    @Published private(set) var loginStatus = SMAppService.mainApp.status
    @Published private(set) var loginMessage = ""

    private var focus: String?
    private var cycle: Cycle?
    private var playback: Playback?
    private var attemptedPlayback: String?
    private var attemptedFocus: FocusTarget?
    private var update: Task<Void, Never>?
    private var stopping = false

    init(defaults: UserDefaults = .standard,
         openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         togglePlayback: @escaping () -> Bool = { CherryAutomation.postPlayPause() },
         runFocusShortcut: @escaping (String) async -> Bool = { await CherryAutomation.runShortcut($0) }) {
        self.defaults = defaults
        self.openURL = openURL
        self.togglePlayback = togglePlayback
        self.runFocusShortcut = runFocusShortcut
        enabled = defaults.bool(forKey: "cherry.enabled")
        track = defaults.string(forKey: "cherry.track") ?? ""
    }

    func save(enabled: Bool, track: String) {
        self.enabled = enabled
        self.track = track.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(enabled, forKey: "cherry.enabled")
        defaults.set(self.track, forKey: "cherry.track")
        if !enabled || self.track.isEmpty { resetPlayback() }
        retry()
    }

    func receive(_ focus: String?, session: String? = nil, phase: String? = nil) {
        self.focus = focus?.isEmpty == false ? focus : nil
        let previous = cycle
        if let session, !session.isEmpty, let phase = Phase(rawValue: phase ?? "") {
            cycle = Cycle(id: session, phase: phase)
        } else {
            cycle = nil
        }
        if previous?.id != cycle?.id || (self.focus == nil && cycle == nil) {
            resetPlayback()
        } else if let cycle, previous?.phase != cycle.phase {
            applyMediaTransition(to: cycle.phase)
        }
        startPlaybackIfNeeded()
        reconcileFocus()
    }

    func retry() {
        attemptedFocus = nil
        attemptedPlayback = nil
        startPlaybackIfNeeded()
        reconcileFocus()
    }

    func stop() async {
        stopping = true
        resetPlayback()
        retry()
        await update?.value
    }

    func refreshSystemStatus() {
        loginStatus = SMAppService.mainApp.status
        hasMediaAccess = CGPreflightPostEventAccess()
    }

    func requestMediaAccess() {
        Self.requestPlayPauseAccess()
        refreshSystemStatus()
    }

    @discardableResult
    static func openAccessibilitySettings() -> Bool {
        let panel = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")!
        if NSWorkspace.shared.open(panel) { return true }
        return NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    @discardableResult
    static func requestPlayPauseAccess() -> Bool {
        guard !CGPreflightPostEventAccess() else { return true }
        _ = CGRequestPostEventAccess()
        return openAccessibilitySettings()
    }

    func setLaunchAtLogin(_ value: Bool) {
        do {
            if value { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginMessage = ""
        } catch {
            loginMessage = error.localizedDescription
        }
        refreshSystemStatus()
    }

    private func resetPlayback() {
        playback = nil
        attemptedPlayback = nil
        if !playbackMessage.isEmpty { playbackMessage = "" }
        if playbackFailed { playbackFailed = false }
    }

    private func startPlaybackIfNeeded() {
        guard enabled, !stopping, cycle?.phase != .rest,
              let id = cycle?.id ?? focus, id != attemptedPlayback,
              let url = YouTubeLink.url(track) else { return }
        let playedKey = cycle == nil ? "cherry.playedFocus" : "cherry.playedSession"
        guard defaults.string(forKey: playedKey) != id else { return }

        attemptedPlayback = id
        playbackFailed = !openURL(url)
        if playbackFailed {
            playbackMessage = tr("Could not open the YouTube link.", "Не удалось открыть ссылку YouTube.")
            return
        }
        defaults.set(id, forKey: playedKey)
        if cycle != nil { playback = .playing }
        playbackMessage = ""
    }

    private func applyMediaTransition(to phase: Phase) {
        guard enabled, !stopping else { return }
        switch (phase, playback) {
        case (.rest, .playing):
            if sendPlayPause() { playback = .pausedByCherry }
        case (.focus, .pausedByCherry):
            playback = sendPlayPause() ? .playing : nil
        default:
            break
        }
    }

    private func sendPlayPause() -> Bool {
        if togglePlayback() {
            playbackMessage = ""
            return true
        }
        hasMediaAccess = CGPreflightPostEventAccess()
        playbackMessage = hasMediaAccess ? tr("Could not send Play/Pause.", "Не удалось отправить клавишу Play/Pause.") :
            tr("Grant StickS3 Voice Accessibility access to send media keys.", "Разрешите StickS3 Voice отправлять медиаклавиши в разделе «Универсальный доступ».")
        return false
    }

    private var focusTarget: FocusTarget {
        guard enabled, !stopping, let focus else { return .off }
        return .on(focus)
    }

    private var ownedFocus: String? {
        get { defaults.string(forKey: "cherry.ownedFocus") }
        set { defaults.set(newValue, forKey: "cherry.ownedFocus") }
    }

    private func reconcileFocus() {
        guard update == nil, attemptedFocus != focusTarget else { return }
        update = Task {
            while attemptedFocus != focusTarget {
                let next = focusTarget
                attemptedFocus = next
                failed = false
                switch next {
                case .on(let focus):
                    if ownedFocus != focus {
                        let shortcut = "Cherry Focus On"
                        guard await runFocusShortcut(shortcut) else {
                            reportShortcutError(shortcut)
                            continue
                        }
                        ownedFocus = focus
                    }
                    message = tr("Do Not Disturb enabled for Cherry.", "Режим «Не беспокоить» включён для Cherry.")
                case .off:
                    if ownedFocus != nil {
                        let shortcut = "Cherry Focus Off"
                        guard await runFocusShortcut(shortcut) else {
                            reportShortcutError(shortcut)
                            continue
                        }
                        ownedFocus = nil
                    }
                    message = enabled ? tr("Waiting for a USB focus session.", "Ожидает этап фокуса по USB.") : tr("Automation off.", "Автоматизация выключена.")
                }
            }
            update = nil
        }
    }

    private func reportShortcutError(_ name: String) {
        failed = true
        message = tr("Could not run “\(name)”. Check Shortcuts.", "Не удалось выполнить «\(name)». Проверьте команду в приложении «Команды».")
    }

    nonisolated static func postPlayPause() -> Bool {
        guard CGPreflightPostEventAccess() else { return false }
        let events = playPauseEvents()
        guard events.count == 2 else { return false }
        for event in events { event.post(tap: .cgSessionEventTap) }
        return true
    }

    nonisolated static func playPauseEvents() -> [CGEvent] {
        [NX_KEYDOWN, NX_KEYUP].compactMap { state in
            // Auxiliary events pack the media key above the press or release state.
            return NSEvent.otherEvent(with: .systemDefined, location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state)),
                timestamp: 0, windowNumber: 0, context: nil,
                subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS),
                data1: (Int(NX_KEYTYPE_PLAY) << 16) | (Int(state) << 8), data2: -1)?.cgEvent
        }
    }

    private static func runShortcut(_ name: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            process.arguments = ["run", name]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { result in
                continuation.resume(returning: result.terminationReason == .exit && result.terminationStatus == 0)
            }
            do {
                try process.run()
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                    if process.isRunning { process.terminate() }
                }
            } catch {
                continuation.resume(returning: false)
            }
        }
    }
}
