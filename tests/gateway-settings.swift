import Foundation

@main struct GatewaySettingsTest {
    static func main() throws {
        let cert = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
        let mac = String(repeating: "a", count: 64)
        let device = String(repeating: "b", count: 64)
        let settings = GatewaySettings()
        let profile = try settings.candidate(hostname: " stick.example.net ", ca: cert,
                                             macToken: mac, deviceToken: device)
        let draft = try GatewaySettings.decode(JSONEncoder().encode(GatewaySettings(draft: profile)))
        precondition(draft.active == nil)
        let restored = try draft.candidate(hostname: profile.host, ca: cert, macToken: "", deviceToken: "")
        precondition(restored == profile)
        do {
            _ = try draft.candidate(hostname: "other.example.net", ca: cert, macToken: "", deviceToken: "")
            preconditionFailure("Client tokens must remain bound to their original server.")
        } catch GatewayError.settings {}

        let oldProfile = GatewayProfile(host: profile.host, ca: cert, token: mac)
        let oldSettings = try GatewaySettings.decode(JSONEncoder().encode(oldProfile))
        precondition(oldSettings.active == oldProfile)
        precondition(oldSettings.active?.deviceToken == nil)

        let saved = try GatewaySettings.decode(JSONEncoder().encode(GatewaySettings(active: profile)))
        precondition(saved.active == profile)
        precondition(saved.draft == nil)
        print("Gateway draft recovery and legacy profile compatibility verified.")
    }
}
