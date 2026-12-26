import SwiftUI
import AppKit

struct FirmwareView: View {
    @EnvironmentObject var model: LibraryModel
    @AppStorage("release.repository") private var customRepo = ""
    @State private var release: FirmwareRelease?
    @State private var busy = false
    @State private var confirm = false
    @State private var restore: URL?
    @State private var stage = 0
    @State private var message = ""
    @State private var backup: URL?
    @State private var confirmedDevice = false
    @State private var migration = false
    private var bundled: String { Bundle.main.object(forInfoDictionaryKey: "FirmwareRepository") as? String ?? "" }
    private var repo: String { bundled.isEmpty ? customRepo : bundled }
    private var stages: [String] {
        [tr("Checking release", "Проверка релиза"), tr("Downloading and verifying", "Загрузка и проверка"),
         tr("Checking USB device", "Проверка USB"), tr("Creating and verifying backup", "Создание и проверка копии"),
         tr("Writing flash", "Запись прошивки"), tr("Verifying flash", "Проверка записи"),
         tr("Waiting for restart", "Ожидание перезапуска")]
    }
    var body: some View {
        Form {
            Section("StickS3 · USB") {
                LabeledContent(tr("Installed", "Установлено"), value: model.firmwareVersion ?? "—")
                if bundled.isEmpty {
                    SettingsField(tr("GitHub repository", "Репозиторий GitHub"), text: $customRepo,
                                  prompt: tr("owner/repository", "владелец/репозиторий"))
                        .onChange(of: customRepo) { release = nil }
                    Text(tr("Only use a repository you trust.", "Используйте только доверенный репозиторий."))
                } else { Text(repo).foregroundStyle(.secondary) }
                Button(tr("Check for updates", "Проверить обновления")) {
                    busy = true
                    stage = 0
                    message = ""
                    release = nil
                    Task {
                        do { release = try await FirmwareRelease.latest(repo) }
                        catch { message = tr("No stable release available. Check the repository and network.",
                                             "Релиз недоступен. Проверьте репозиторий и сеть.") }
                        busy = false
                    }
                }.disabled(repo.isEmpty)
                if let release {
                    LabeledContent(tr("Latest stable", "Последняя стабильная"), value: release.tag_name)
                    Text(String((release.body ?? "").prefix(800))).font(.caption)
                }
            }
            Section(tr("Installation and recovery", "Установка и восстановление")) {
                Text(tr("Connect only one StickS3 using a data cable. For first install or recovery, hold Power until green flashes, then release. Keep USB connected.",
                        "Подключите один StickS3 кабелем передачи данных. Для первой установки или восстановления удерживайте питание до мигания зелёного индикатора. Не отключайте USB."))
                Toggle(tr("I verified the board is an M5Stack StickS3", "Я проверил модель платы M5Stack StickS3"), isOn: $confirmedDevice)
                HStack {
                    Button(model.firmwareVersion == nil ? tr("First install", "Первая установка") : tr("Update", "Обновить")) {
                        restore = nil
                        migration = model.firmwareVersion == nil
                        confirm = true
                    }.disabled(release == nil)
                    Button(tr("Restore backup…", "Восстановить копию…")) {
                        let panel = NSOpenPanel()
                        panel.directoryURL = URL.applicationSupportDirectory.appendingPathComponent("StickS3 Voice/Backups")
                        if panel.runModal() == .OK, let url = panel.url { restore = url; confirm = true }
                    }
                }.disabled(!confirmedDevice)
            }
            if busy { ProgressView(stages[stage], value: Double(stage + 1), total: 7) }
            if !message.isEmpty { Text(message).textSelection(.enabled) }
            if let backup {
                Button(tr("Show backup in Finder", "Показать копию в Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([backup])
                }
            }
        }
        .formStyle(.grouped)
        .disabled(busy || model.flashing)
        .interactiveDismissDisabled(busy)
        .alert(tr("Write to StickS3?", "Записать на StickS3?"), isPresented: $confirm) {
            Button(tr("Cancel", "Отмена"), role: .cancel) {}
            Button(tr("Continue", "Продолжить"), role: .destructive) { Task { await install() } }
        } message: {
            Text(restore != nil ? tr("Replace all device data with the selected backup?", "Заменить все данные выбранной копией?") :
                 migration ? tr("A verified private backup will be saved first. A different layout will erase settings and recordings.",
                                "Сначала создадим проверенную личную копию. При другой разметке настройки и записи будут удалены.") :
                 tr("Update the application partition and keep settings and recordings.", "Обновить приложение, сохранив настройки и записи."))
        }
    }

    @MainActor private func install() async {
        guard !busy, !model.flashing else { return }
        busy = true
        message = ""
        defer { busy = false }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var paused = false
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            stage = 1
            let manifest = restore == nil ? try await release?.prepare(in: dir) : nil
            stage = 2
            let ports = StickSerial.ports()
            guard ports.count == 1, let port = ports.first else { throw FlashFailure.port }
            try await model.pauseUSB()
            paused = true
            let tool = FlashTool(port: port, directory: dir)
            let id = try await tool.identify()
            if let file = restore {
                stage = 4
                try await tool.restore(file, device: id)
            } else if let manifest {
                if migration {
                    stage = 3
                    backup = try await tool.backup(id)
                }
                try await tool.install(manifest, migration: migration) { stage = $0 }
            } else { throw FlashFailure.download }
            stage = 6
            await model.resumeUSB()
            paused = false
            if let manifest {
                for _ in 0..<30 {
                    if model.firmwareVersion == manifest.version { break }
                    try await Task.sleep(for: .seconds(1))
                }
                guard model.firmwareVersion == manifest.version else { throw FlashFailure.reconnect }
            }
            message = tr("Flash verified. Reconnect USB if needed.", "Запись проверена. При необходимости переподключите USB.")
        } catch {
            if paused { await model.resumeUSB() }
            switch error {
            case FlashFailure.incompatible: message = tr("Incompatible image, chip or layout.", "Несовместимый образ, чип или разметка.")
            case FlashFailure.backup: message = tr("Invalid backup or device ID.", "Копия повреждена или от другого устройства.")
            case FlashFailure.port: message = tr("Connect exactly one StickS3.", "Подключите один StickS3.")
            case FlashFailure.reconnect: message = tr("Written and verified. Reconnect USB to confirm version.", "Запись проверена. Переподключите USB для сверки версии.")
            default: message = stages[stage] + " · " + tr("Failed. Check the release and USB cable. Retry in download mode.", "Ошибка. Проверьте релиз и USB. Повторите в режиме загрузчика.")
            }
        }
    }
}

struct SetupView: View {
    @EnvironmentObject var model: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var step = 0
    private var titles: [String] {
        [tr("Welcome", "Добро пожаловать"), tr("Connect StickS3", "Подключите StickS3"), tr("Firmware", "Прошивка"),
         tr("Pair your device", "Сопряжение"), tr("Device settings", "Параметры устройства"),
         tr("Optional services", "Дополнительные сервисы"), tr("Ready", "Готово")]
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ProgressView(value: Double(step + 1), total: 7)
            Text(titles[step]).font(.title.bold())
            switch step {
            case 0: Text(tr("Record voice notes with StickS3 and import them over USB. You need a data cable. Online services are optional.",
                            "Записывайте заметки на StickS3 и переносите их по USB. Нужен кабель передачи данных. Онлайн-сервисы необязательны."))
            case 1: Text(tr("Connect one StickS3 directly to this Mac. A new board may need firmware first.",
                            "Подключите один StickS3 к Mac. Для новой платы сначала установите прошивку."))
                Text(model.connection)
            case 2: FirmwareView()
            case 3:
                Text(tr("Press Pair, then confirm with A on the device.", "Нажмите «Сопрячь» и подтвердите кнопкой A на устройстве."))
                Text(model.connection)
                Button(tr("Pair", "Сопрячь"), action: model.pair).disabled(!model.canPair || model.pairing || model.paired)
            case 4, 5:
                Text(step == 4 ? tr("Set up Wi-Fi, weather, brightness and audio in Device.", "Укажите Wi-Fi, город, яркость и звук в разделе «Устройство».") :
                    tr("Use OpenAI for summaries, Todoist for tasks or Diarynchy for webhook uploads. Each needs your own credentials.",
                       "OpenAI создаёт сводки, Todoist — задачи, Diarynchy отправляет аудио на ваш вебхук. Укажите свои ключи."))
                ScrollView { PreferencesView(initialTab: step == 4 ? 0 : 2).id(step) }
            default:
                Text(model.connection)
                Text(tr("Choose Diary on StickS3, press A to record and press A again to finish. Connect USB to import.",
                        "Откройте Diary, нажмите A для записи и ещё раз A для завершения. Подключите USB для импорта."))
            }
            Spacer()
            HStack {
                Button(tr("Close setup", "Закрыть мастер")) { dismiss() }
                Spacer()
                if step > 0 { Button(tr("Back", "Назад")) { step -= 1 } }
                Button(step == 6 ? tr("Done", "Готово") : tr("Next", "Далее")) {
                    if step == 6 { dismiss() } else { step += 1 }
                }.keyboardShortcut(.defaultAction)
            }.disabled(model.flashing)
        }.padding(24).frame(width: 740, height: min(730, (NSScreen.main?.visibleFrame.height ?? 760) - 90)).interactiveDismissDisabled(model.flashing)
    }
}
