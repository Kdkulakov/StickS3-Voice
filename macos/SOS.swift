import AppKit
import Combine
import Foundation

@MainActor
final class SOSAutomation: ObservableObject {
    private let defaults: UserDefaults
    private let openURL: (URL) -> Bool
    @Published private(set) var track: String
    @Published private(set) var message = ""

    init(defaults: UserDefaults = .standard, openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.defaults = defaults
        self.openURL = openURL
        track = defaults.string(forKey: "sos.track") ?? ""
    }

    func save(track: String) {
        self.track = track.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(self.track, forKey: "sos.track")
        message = ""
    }

    func receive(_ request: String?) {
        guard let request, !request.isEmpty, defaults.string(forKey: "sos.handledRequest") != request else { return }
        defaults.set(request, forKey: "sos.handledRequest")
        guard let url = YouTubeLink.url(track, allowPlaylist: false) else {
            message = tr("Add a video URL in SOS settings.", "Добавьте ссылку на ролик в настройках SOS.")
            return
        }
        message = openURL(url) ? tr("Video opened in browser.", "Ролик открыт в браузере.") : tr("Failed to open YouTube. Trigger SOS again.", "Не удалось открыть ролик YouTube. Вызовите SOS снова.")
    }
}
