import SwiftUI
import AppKit

struct FirmwareView: View {
    @EnvironmentObject var model: LibraryModel

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Button {
                if let task = model.firmwareTask { task.cancel() }
                else { model.startFirmwareInstall() }
            } label: {
                if model.waitingForFirmware {
                    Text(tr("Cancel", "Отмена"))
                } else {
                    Label(tr("Flash firmware to device", "Залить прошивку на устройство"),
                          systemImage: "arrow.down.to.line")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.firmwareTask != nil && !model.waitingForFirmware)
            if model.firmwareTask != nil { ProgressView().controlSize(.small) }
            if !model.firmwareStatus.isEmpty {
                Text(model.firmwareStatus).multilineTextAlignment(.center).textSelection(.enabled)
            }
            Spacer()
        }
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear {
            if model.waitingForFirmware { model.firmwareTask?.cancel() }
        }
    }
}

extension LibraryModel {
    func chooseFirmwareBackup() {
        guard firmwareTask == nil, !flashing else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = URL.applicationSupportDirectory.appendingPathComponent("StickS3 Voice/Backups")
        guard panel.runModal() == .OK, let file = panel.url,
              confirmFlash(tr("Restore the selected backup? All data on the connected StickS3 will be replaced.",
                              "Восстановить выбранную копию? Все данные подключённого StickS3 будут заменены.")) else { return }
        startFirmwareInstall(restore: file)
    }

    private func confirmFlash(_ text: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = text
        alert.alertStyle = .warning
        alert.addButton(withTitle: tr("Cancel", "Отмена"))
        alert.addButton(withTitle: tr("Continue", "Продолжить"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    func startFirmwareInstall(restore: URL? = nil) {
        guard firmwareTask == nil, !flashing else { return }
        firmwareStatus = tr("Connect one StickS3 via USB…", "Подключите один StickS3 по USB…")
        waitingForFirmware = restore == nil
        firmwareTask = Task {
            await installFirmware(restore: restore)
            waitingForFirmware = false
            firmwareTask = nil
            if restore != nil {
                let alert = NSAlert()
                alert.messageText = firmwareStatus
                alert.runModal()
            }
        }
    }

    private func installFirmware(restore: URL?) async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var paused = false
        do {
            if restore != nil && StickSerial.ports().count != 1 { throw FlashFailure.port }
            let port = try await FirmwareUSB.waitForPort()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var manifest: FirmwareManifest?
            var firstInstall = false
            if restore == nil {
                firmwareStatus = tr("Downloading and verifying the latest firmware…", "Загружаю и проверяю последнюю прошивку…")
                let release = try await FirmwareRelease.latest()
                manifest = try await release.prepare(in: dir)
                // USB can enumerate before the running firmware replies to hello.
                for _ in 0..<10 where firmwareVersion == nil {
                    guard StickSerial.ports() == [port] else { throw FlashFailure.port }
                    try await Task.sleep(for: .milliseconds(500))
                }
                firstInstall = firmwareVersion == nil
                if firstInstall {
                    guard confirmFlash(tr("Unrecognized board. Continue only if this is an M5Stack StickS3. A first installation can erase settings and recordings after backup.",
                                          "Плата не распознана. Продолжайте только для M5Stack StickS3. При первой установке после создания копии могут быть удалены настройки и записи.")) else {
                        throw CancellationError()
                    }
                }
            }
            try Task.checkCancellation()
            guard StickSerial.ports() == [port] else { throw FlashFailure.port }
            firmwareStatus = tr("Checking StickS3. Keep USB connected.", "Проверяю StickS3. Не отключайте USB.")
            waitingForFirmware = false
            try await pauseUSB()
            paused = true
            let tool = FlashTool(port: port, directory: dir)
            let id = try await tool.identify()
            if let file = restore {
                firmwareStatus = tr("Restoring backup…", "Восстанавливаю копию…")
                try await tool.restore(file, device: id)
            } else if let manifest {
                firmwareStatus = tr("Creating and verifying backup…", "Создаю и проверяю резервную копию…")
                _ = try await tool.backup(id)
                try await tool.install(manifest, migration: firstInstall) { stage in
                    self.firmwareStatus = stage == 4 ? tr("Writing firmware. Keep USB connected.", "Записываю прошивку. Не отключайте USB.")
                        : tr("Verifying flash…", "Проверяю запись…")
                }
            }
            firmwareStatus = tr("Waiting for restart…", "Ожидаю перезапуска…")
            await resumeUSB()
            paused = false
            if let manifest {
                for _ in 0..<60 {
                    if firmwareVersion == manifest.version { break }
                    try await Task.sleep(for: .seconds(1))
                }
                guard firmwareVersion == manifest.version else { throw FlashFailure.reconnect }
                firmwareStatus = tr("Installed firmware ", "Установлена прошивка ") + manifest.version
            } else {
                firmwareStatus = tr("Backup restored.", "Копия восстановлена.")
            }
        } catch {
            if paused { await resumeUSB() }
            switch error {
            case is CancellationError: firmwareStatus = ""
            case FlashFailure.unavailable:
                firmwareStatus = tr("No public firmware release available on GitHub.", "На GitHub нет доступного публичного релиза прошивки.")
            case FlashFailure.incompatible: firmwareStatus = tr("Incompatible image, chip or layout.", "Несовместимый образ, чип или разметка.")
            case FlashFailure.backup: firmwareStatus = tr("Invalid backup or device ID.", "Копия повреждена или от другого устройства.")
            case FlashFailure.port: firmwareStatus = tr("Connect exactly one StickS3 and retry.", "Подключите один StickS3 и повторите попытку.")
            case FlashFailure.reconnect: firmwareStatus = tr("Written and verified. Reconnect USB to confirm version.", "Запись проверена. Переподключите USB для сверки версии.")
            case FlashFailure.tool: firmwareStatus = tr("USB error. Hold Power until green flashes, release and retry.", "Ошибка USB. Удерживайте питание до мигания зелёного индикатора, отпустите и повторите попытку.")
            case let device as StickError: firmwareStatus = device.localizedDescription
            default: firmwareStatus = Task.isCancelled ? "" : tr("Unable to download or verify firmware. Check your connection and retry.", "Не удалось загрузить или проверить прошивку. Проверьте интернет и повторите попытку.")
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
