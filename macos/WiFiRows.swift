import SwiftUI

// A field can finish editing after SwiftUI removes its row. Bind directly to
// the draft so a delayed edit never reads an array index or touches another SSID.
@Observable
final class WiFiDraft: Identifiable {
    let id = UUID()
    var ssid: String
    var password = ""
    let saved: SavedWiFi?
    var replacePassword = false

    init(ssid: String, saved: SavedWiFi? = nil) {
        self.ssid = ssid
        self.saved = saved
    }

    // Only a completely untouched new row may be ignored. Clearing the name of
    // a saved network must never implicitly delete it.
    var emptyNewRow: Bool { saved == nil && ssid.isEmpty && password.isEmpty }
    var sameSSID: Bool { saved?.ssid.utf8.elementsEqual(ssid.utf8) == true }
    var changesPassword: Bool { replacePassword || !sameSSID }
    var edit: WiFiEdit { WiFiEdit(ssid: ssid, password: changesPassword ? password : nil) }
    var valid: Bool {
        !ssid.isEmpty && ssid.utf8.count <= 32 && !ssid.utf8.contains(0) &&
        (!changesPassword || password.isEmpty ||
            ((8...63).contains(password.utf8.count) && password.utf8.allSatisfy { (32...126).contains($0) }))
    }
}

struct WiFiRows: View {
    @Binding var networks: [WiFiDraft]

    var body: some View {
        ForEach(networks) { draft in
            @Bindable var network = draft
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .bottom, spacing: 10) {
                    SettingsField(tr("Network name", "Имя сети"), text: $network.ssid,
                                  prompt: tr("Enter the Wi-Fi name (SSID)", "Введите название сети Wi-Fi (SSID)"))
                    Button(role: .destructive) {
                        networks.removeAll { $0.id == draft.id }
                    } label: {
                        Image(systemName: "trash")
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(tr("Delete network", "Удалить сеть"))
                }
                if network.sameSSID {
                    Toggle(tr("Replace password", "Заменить пароль"), isOn: $network.replacePassword)
                        .toggleStyle(.checkbox)
                        .onChange(of: network.replacePassword) { _, enabled in
                            if !enabled { network.password = "" }
                        }
                }
                if network.changesPassword {
                    SettingsField(tr("Wi-Fi password", "Пароль Wi-Fi"), text: $network.password,
                                  prompt: tr("Leave blank for an open network", "Для открытой сети оставьте пустым"), kind: .secret)
                } else if network.saved?.hasPassword == false {
                    Text(tr("Open network", "Открытая сеть")).foregroundStyle(.secondary).font(.caption)
                }
            }
            .padding(.vertical, 5)
        }
    }
}
