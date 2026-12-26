import SwiftUI

@main struct WiFiDeletionTests {
    @MainActor static func main() {
        func status(_ fields: String) -> USBResponse {
            let json = #"{"seq":1,"ok":true,"wifiConnected":\#(fields)}"#
            return try! JSONDecoder().decode(USBResponse.self, from: Data(json.utf8))
        }
        let offline = status("false").wifiMessage
        precondition(status(#"false,"wifiStage":"unknown""#).wifiMessage == offline)
        precondition(status(#"true,"wifiStage":"auth""#).wifiMessage == status("true").wifiMessage)
        for stage in ["unconfigured", "not_found", "security", "auth", "init_failed", "scan_failed", "joining", "scanning", "disconnected", "connect_failed"] {
            precondition(status(#"false,"wifiStage":"\#(stage)""#).wifiMessage != offline)
        }
        let empty = WiFiDraft(ssid: "")
        let new = WiFiDraft(ssid: "Example")
        new.password = "example-only"
        let edits = [new, empty].filter { !$0.emptyNewRow }.map(\.edit)
        let request = DeviceOptions(networks: edits, location: nil)
        let saved = SavedWiFi(ssid: "Example", hasPassword: true)
        precondition(request.matchesNetworks([saved]))
        precondition(!request.matchesNetworks(nil))
        precondition(!request.matchesNetworks([]))
        precondition(!request.matchesNetworks([saved, saved]))
        precondition(!request.matchesNetworks([SavedWiFi(ssid: "Example", hasPassword: false)]))
        precondition(!request.matchesNetworks([SavedWiFi(ssid: "Old", hasPassword: true)]))
        precondition(DeviceOptions(networks: [], location: nil).matchesNetworks([]))
        let existing = WiFiDraft(ssid: saved.ssid, saved: saved)
        precondition(DeviceOptions(networks: [existing.edit], location: nil).matchesNetworks([saved]))
        existing.ssid = ""
        precondition(!existing.emptyNewRow && !existing.valid)
        empty.password = "example-only"
        precondition(!empty.emptyNewRow && !empty.valid)
        for (count, index) in [(1, 0), (3, 0), (3, 1), (3, 2)] {
            var networks = (0..<count).map { WiFiDraft(ssid: "Network-\($0)") }
            @Bindable var editing = networks[index]
            let ssid = $editing.ssid
            let password = $editing.password
            let replace = $editing.replacePassword
            let expected = networks.filter { $0.id != editing.id }.map(\.ssid)
            networks.removeAll { $0.id == editing.id }
            // SystemTextField may read and write bindings during the next layout pass.
            precondition(ssid.wrappedValue == "Network-\(index)")
            ssid.wrappedValue = "late edit"
            password.wrappedValue = "test-only"
            replace.wrappedValue = true
            precondition(networks.map(\.ssid) == expected)
            precondition(networks.allSatisfy { $0.password.isEmpty && !$0.replacePassword })
            networks = [WiFiDraft(ssid: "Reloaded", saved: SavedWiFi(ssid: "Reloaded", hasPassword: true))]
            ssid.wrappedValue = "after reload"
            precondition(networks[0].edit.ssid == "Reloaded" && networks[0].edit.password == nil)
        }
        print("Wi-Fi deletion and delayed edits verified.")
    }
}
