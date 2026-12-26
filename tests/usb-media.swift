import Foundation

@main
struct USBMediaTests {
    @MainActor
    static func main() async throws {
        let suite = "USBMediaTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let cherryLink = "https://www.youtube.com/playlist?list=cherry"
        let sosLink = "https://youtu.be/sos"
        var opened: [String] = []
        var toggles = 0
        var allowMediaKey = true
        var shortcuts: [String] = []
        let cherry = CherryAutomation(defaults: defaults, openURL: {
            opened.append($0.absoluteString)
            return true
        }, togglePlayback: {
            toggles += 1
            return allowMediaKey
        }, runFocusShortcut: {
            shortcuts.append($0)
            return false
        })
        let sos = SOSAutomation(defaults: defaults, openURL: {
            opened.append($0.absoluteString)
            return true
        })
        func poll(_ json: String) throws {
            let status = try JSONDecoder().decode(USBResponse.self, from: Data(json.utf8))
            cherry.receive(status.cherryFocus, session: status.cherrySession, phase: status.cherryPhase)
            sos.receive(status.sosRequest)
        }

        cherry.save(enabled: true, track: cherryLink)
        try poll(#"{"seq":1,"ok":true,"cherryFocus":"focus-1","cherrySession":"cycle-1","cherryPhase":"focus","sosRequest":""}"#)
        cherry.receive("focus-1", session: "cycle-1", phase: "focus")
        let deadline = ContinuousClock.now + .seconds(1)
        while !cherry.failed && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        precondition(shortcuts == ["Cherry Focus On"] && cherry.failed)
        precondition(opened == [cherryLink] && toggles == 0)
        cherry.receive("", session: "cycle-1", phase: "break")
        cherry.receive("", session: "cycle-1", phase: "break")
        precondition(toggles == 1)
        cherry.receive("focus-2", session: "cycle-1", phase: "focus")
        cherry.receive("focus-2", session: "cycle-1", phase: "focus")
        precondition(opened == [cherryLink] && toggles == 2)

        cherry.receive(nil, session: "cycle-1", phase: "break")
        cherry.receive(nil)
        cherry.receive("focus-3", session: "cycle-1", phase: "focus")
        precondition(opened == [cherryLink] && toggles == 3)

        cherry.receive(nil, session: "cycle-2", phase: "break")
        precondition(opened.count == 1 && toggles == 3)
        cherry.receive("focus-4", session: "cycle-2", phase: "focus")
        precondition(opened.count == 2 && toggles == 3)
        allowMediaKey = false
        cherry.receive(nil, session: "cycle-2", phase: "break")
        precondition(toggles == 4 && !cherry.playbackMessage.isEmpty)
        allowMediaKey = true
        cherry.receive("focus-5", session: "cycle-2", phase: "focus")
        precondition(toggles == 4)
        cherry.receive(nil, session: "cycle-2", phase: "break")
        cherry.save(enabled: false, track: cherryLink)
        cherry.receive("focus-6", session: "cycle-2", phase: "focus")
        precondition(toggles == 5 && opened.count == 2)

        cherry.save(enabled: true, track: cherryLink)
        try poll(#"{"seq":2,"ok":true,"cherryFocus":"legacy-1"}"#)
        cherry.receive(nil)
        cherry.receive("legacy-1")
        cherry.receive("legacy-2")
        precondition(opened == Array(repeating: cherryLink, count: 4) && toggles == 5)
        await cherry.stop()

        sos.receive(nil)
        sos.receive("")
        sos.receive("sos-1")
        precondition(opened.count == 4 && !sos.message.isEmpty)
        sos.save(track: sosLink)
        sos.receive("sos-1")
        precondition(opened.count == 4)
        try poll(#"{"seq":3,"ok":true,"cherryFocus":"","cherrySession":"","cherryPhase":"","sosRequest":"sos-2"}"#)
        sos.receive("sos-2")
        let reopened = SOSAutomation(defaults: defaults, openURL: {
            opened.append($0.absoluteString)
            return true
        })
        reopened.receive("sos-2")
        reopened.receive("sos-3")
        precondition(opened.suffix(2).allSatisfy { $0 == sosLink } && opened.count == 6)
        precondition(YouTubeLink.url(cherryLink, allowPlaylist: false) == nil)
        precondition(YouTubeLink.url("https://youtu.be.example.org/sos") == nil)
        print("USB media checks passed")
    }
}
