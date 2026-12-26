import AppKit
import AVFoundation
import Carbon.HIToolbox
import Combine
import ServiceManagement
import SwiftUI

private let accent = Color(red: 0.45, green: 0.92, blue: 1)
private let surface = Color(red: 0.063, green: 0.103, blue: 0.165)
private let panel = Color(red: 0.084, green: 0.14, blue: 0.219)
private let backdrop = Color(red: 0.032, green: 0.055, blue: 0.093)
private let copy = Color(red: 0.94, green: 0.97, blue: 1)
private let mutedCopy = Color(red: 0.66, green: 0.75, blue: 0.83)

private struct ConsoleButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    var primary = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 13)
            .frame(minHeight: 34)
            .foregroundStyle(primary ? backdrop : copy)
            .background(primary ? accent : panel, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(accent.opacity(primary ? 0 : 0.23)))
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.48)
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = LibraryModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        model.start()
        model.macRemote.start()
    }

    func applicationDidBecomeActive(_ notification: Notification) { model.macRemote.refreshPermissions() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !model.flashing else { return .terminateCancel }
        Task {
            model.macRemote.stop()
            await model.cherry.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct StickVoiceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("StickS3 Voice", id: "diary") {
            LibraryView()
                .environmentObject(delegate.model)
                .frame(minWidth: 780, minHeight: 500)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1060, height: 690)
        .commands {
            CommandGroup(after: .appSettings) {
                Button(tr("Run Setup Assistant…", "Запустить мастер настройки…")) { delegate.model.showSetup = true }
                    .disabled(delegate.model.flashing)
                Button(tr("Restore StickS3 backup…", "Восстановить копию StickS3…")) {
                    delegate.model.chooseFirmwareBackup()
                }.disabled(delegate.model.firmwareTask != nil || delegate.model.flashing)
            }
        }
        Settings {
            PreferencesView()
                .environmentObject(delegate.model)
                .frame(width: 680)
                .preferredColorScheme(.dark)
                .tint(accent)
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject private var model: LibraryModel
    @State private var search = ""
    @State private var collection: RecordingKind = .diary
    @State private var noteToDelete: Note?
    @State private var confirmsDeletion = false
    @State private var projectorKeyboard = false

    private var recordings: [Note] { model.notes.filter { ($0.kind ?? .diary) == collection } }

    var matches: [Note] {
        guard !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return recordings }
        return recordings.filter {
            ([$0.label, $0.transcript ?? "", $0.taskDescription ?? ""] + ($0.points ?? []))
                .contains { $0.localizedStandardContains(search) }
        }
    }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 248, idealWidth: 290, maxWidth: 355)
            VStack(spacing: 0) {
                connectionBar
                Divider().overlay(accent.opacity(0.1))
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
            .background(backdrop)
        }
        .foregroundStyle(copy)
        .tint(accent)
        .sheet(isPresented: $model.showSetup) {
            SetupView().environmentObject(model)
        }
        .sheet(isPresented: $projectorKeyboard) {
            ProjectorKeyboardView(remote: model.macRemote)
        }
        .onChange(of: collection) { _, _ in
            search = ""
            model.selected = recordings.first?.id
        }
        .alert(noteToDelete?.isTodoist == true ? tr("Delete task recording?", "Удалить запись задачи?") : tr("Delete note?", "Удалить заметку?"), isPresented: $confirmsDeletion, presenting: noteToDelete) { note in
            Button(tr("Delete", "Удалить"), role: .destructive) {
                var visible = matches
                let index = visible.firstIndex { $0.id == note.id } ?? 0
                visible.removeAll { $0.id == note.id }
                let next = visible.isEmpty ? nil : visible[min(index, visible.count - 1)].id
                model.delete(note, selecting: next)
                noteToDelete = nil
            }
            Button(tr("Cancel", "Отмена"), role: .cancel) { noteToDelete = nil }
        } message: { note in
            if note.isTodoist {
                Text(tr("Remove “\(note.label)” from this Mac? Existing Todoist tasks are kept.", "Запись «\(note.label)» будет удалена с Mac. Если задача уже отправлена, она останется в Todoist."))
            } else if note.isDiarynchy {
                Text(tr("Remove audio for “\(note.label)” from this Mac?", "Аудио «\(note.label)» будет удалено с Mac."))
            } else {
                Text(tr("Remove audio, transcript and summary for “\(note.label)” from this Mac?", "Аудио, транскрипция и тезисы заметки «\(note.label)» будут удалены с Mac."))
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker(tr("Recordings", "Записи"), selection: $collection) {
                Text("Diary").tag(RecordingKind.diary)
                Text("Diarynchy").tag(RecordingKind.diarynchy)
                Text("Todoist").tag(RecordingKind.todoist)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 15).padding(.top, 18)
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(mutedCopy)
                TextField(collection == .todoist ? tr("Search tasks", "Поиск задач") : tr("Search notes", "Поиск заметок"), text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(mutedCopy)
                    }.buttonStyle(.plain).accessibilityLabel(tr("Clear search", "Очистить поиск"))
                }
            }
            .padding(.horizontal, 11).frame(height: 35)
            .background(backdrop, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(accent.opacity(0.16)))
            .padding(.horizontal, 15)
            ScrollView {
                LazyVStack(spacing: 7) {
                    ForEach(matches) { note in
                        Button { model.selected = note.id } label: { noteRow(note) }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(model.selected == note.id ? .isSelected : [])
                    }
                }.padding(.horizontal, 10).padding(.bottom, 12)
            }
            .onMoveCommand(perform: moveSelection)
            if let progress = model.transfer {
                ProgressView(value: progress).accessibilityLabel(tr("Importing audio", "Импорт записи")).padding(.horizontal, 17)
            }
            if let issue = model.issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(mutedCopy).padding([.horizontal, .bottom], 16)
            }
        }
        .frame(maxHeight: .infinity)
        .background(surface)
    }

    private func noteRow(_ note: Note) -> some View {
        let selected = model.selected == note.id
        let status = model.processing == note.id ? model.processingLabel : note.status

        return HStack(alignment: .top, spacing: 11) {
            Image(systemName: "waveform")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(selected ? accent : mutedCopy)
                .frame(width: 33, height: 33)
                .background(accent.opacity(selected ? 0.13 : 0.07), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(note.label).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(note.date, format: .dateTime.day().month(.abbreviated).hour().minute())
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(mutedCopy).lineLimit(1)
                Text(status).font(.system(size: 11, weight: .medium))
                    .foregroundStyle(note.points != nil || note.taskSent || note.diarynchySentAt != nil ? accent : mutedCopy)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .frame(minHeight: 70)
        .background(selected ? panel : Color.clear, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(accent.opacity(selected ? 0.3 : 0)))
        .overlay(alignment: .leading) {
            if selected { Capsule().fill(accent).frame(width: 2).padding(.vertical, 10) }
        }
        .contentShape(Rectangle())
    }

    private func moveSelection(_ direction: MoveCommandDirection) {
        guard !matches.isEmpty, direction == .up || direction == .down else { return }
        let index = matches.firstIndex { $0.id == model.selected } ?? (direction == .down ? -1 : matches.count)
        model.selected = matches[min(matches.count - 1, max(0, index + (direction == .down ? 1 : -1)))].id
    }

    private var connectionBar: some View {
        HStack(spacing: 11) {
            Image(systemName: model.paired ? "cable.connector" : "cable.connector.slash")
                .foregroundStyle(model.paired ? accent : mutedCopy)
                .accessibilityHidden(true)
            Text(model.connection).font(.system(size: 12, weight: .medium)).foregroundStyle(mutedCopy)
                .lineLimit(1).help(model.connection)
            Spacer(minLength: 12)
            if model.canPair && !model.pairing {
                Button(action: model.pair) { control(tr("Pair", "Сопрячь"), icon: "link") }.buttonStyle(ConsoleButton())
            }
            Button { projectorKeyboard = true } label: {
                control(tr("Projector", "Проектор"), icon: "keyboard")
            }.buttonStyle(ConsoleButton())
            SettingsLink { control(tr("Settings", "Настройки"), icon: "gearshape") }.buttonStyle(ConsoleButton())
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
        .background(surface)
    }

    @ViewBuilder private var detail: some View {
        if !search.isEmpty && matches.isEmpty {
            ContentUnavailableView.search(text: search)
        } else if let note = matches.first(where: { $0.id == model.selected }) {
            NoteView(note: note) {
                noteToDelete = note
                confirmsDeletion = true
            }
            .id(note.id)
        } else if collection == .todoist && recordings.isEmpty {
            ContentUnavailableView(tr("Voice tasks", "Голосовые задачи"), systemImage: "checklist",
                                   description: Text(tr("Select Todoist on StickS3, dictate a task and connect via USB.", "Выберите Todoist на StickS3, продиктуйте задачу и подключите устройство к Mac.")))
        } else if collection == .diarynchy && recordings.isEmpty {
            ContentUnavailableView("Diarynchy", systemImage: "waveform",
                                   description: Text(tr("Connect StickS3 via USB to import pending recordings.", "Подключите StickS3 по USB, чтобы импортировать записи, ожидающие отправки.")))
        } else if recordings.isEmpty {
            ContentUnavailableView(tr("Voice diary", "Голосовой дневник"), systemImage: "waveform",
                                   description: Text(model.paired ? tr("Start a recording in Diary on StickS3.", "Начните запись в Diary на StickS3.") :
                                                        tr("Connect StickS3 to your Mac using USB.", "Подключите StickS3 к Mac кабелем USB.")))
        } else {
            ContentUnavailableView(collection == .todoist ? tr("Select a task recording", "Выберите запись задачи") : tr("Select a note", "Выберите заметку"),
                                   systemImage: "waveform")
        }
    }
}

private struct ProjectorKeyboardView: View {
    @ObservedObject var remote: MacRemote
    @Environment(\.dismiss) private var dismiss

    private var status: String {
        guard remote.connected else {
            return remote.hasSavedDevice ? remote.status : tr("Pair S3 Mac in Settings → Mac", "Сопрягите S3 Mac в «Настройки → Mac»")
        }
        switch remote.projectorConnection {
        case .opening: return tr("Connecting…", "Подключение…")
        case .openTile: return tr("Open Projector on StickS3", "Откройте плитку «Проектор» на StickS3")
        case .pairing: return tr("Select S3 Projector in the projector Bluetooth menu", "Выберите S3 Projector в меню Bluetooth проектора")
        case .ready: return remote.projectorKeyFailed ? tr("Key not sent. Try again.", "Клавиша не отправлена. Повторите нажатие.") : tr("Bluetooth control active", "Управление по Bluetooth активно")
        case .unavailable: return tr("Could not start the StickS3 keyboard", "Не удалось запустить клавиатуру StickS3")
        case .connecting: return tr("Connecting keyboard to projector…", "Подключение клавиатуры к проектору…")
        case .reconnecting: return tr("Reconnecting to S3 Projector…", "Переподключение к сохранённому S3 Projector…")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(tr("Projector keyboard", "Клавиатура проектора")).font(.title2.weight(.semibold))
            Text(status).foregroundStyle(mutedCopy)
            HStack(spacing: 8) {
                ForEach([ProjectorKey.up, .down, .left, .right, .ok], id: \.self) { key in
                    Button(key == .ok ? "Enter → OK" : key.label) { remote.sendProjectorKey(key) }
                        .buttonStyle(ConsoleButton())
                }
            }
            .disabled(!remote.connected || remote.projectorConnection != .ready)
            HStack(spacing: 8) {
                Button(tr("Esc · Back", "Esc · Назад")) { remote.sendProjectorKey(.back) }
                    .buttonStyle(ConsoleButton())
                Button(tr("Home", "Home · Домой")) { remote.sendProjectorKey(.home) }
                    .buttonStyle(ConsoleButton())
            }
            .disabled(!remote.connected || remote.projectorConnection != .ready)
            HStack {
                if let key = remote.lastProjectorKey {
                    Text(tr("StickS3 received \(key.label)", "StickS3 принял \(key.label)")).foregroundStyle(mutedCopy)
                }
                Spacer()
                Button(tr("Close", "Закрыть")) { dismiss() }
                    .buttonStyle(ConsoleButton())
                    .keyboardShortcut("w", modifiers: .command)
            }
        }
        .padding(24)
        .frame(width: 430)
        .background(surface)
        .background(ProjectorKeyboardInput(remote: remote))
        .foregroundStyle(copy)
        .onAppear { remote.setProjectorActive(true) }
        .onDisappear { remote.setProjectorActive(false) }
    }
}

private struct ProjectorKeyboardInput: NSViewRepresentable {
    let remote: MacRemote

    final class InputView: NSView {
        weak var remote: MacRemote?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow,
                      event.window == nil || event.window === window,
                      let remote = self.remote,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
                let key: ProjectorKey
                switch Int(event.keyCode) {
                case kVK_UpArrow: key = .up
                case kVK_DownArrow: key = .down
                case kVK_LeftArrow: key = .left
                case kVK_RightArrow: key = .right
                case kVK_Return, kVK_ANSI_KeypadEnter: key = .ok
                case kVK_Escape, kVK_Delete: key = .back
                case kVK_Home, kVK_ANSI_H: key = .home
                default: return event
                }
                guard remote.connected, remote.projectorConnection == .ready else {
                    return key == .back && event.keyCode == UInt16(kVK_Escape) ? nil : event
                }
                if !event.isARepeat || [.up, .down, .left, .right].contains(key) { remote.sendProjectorKey(key) }
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }

    func makeNSView(context: Context) -> InputView {
        let view = InputView()
        view.remote = remote
        return view
    }

    func updateNSView(_ view: InputView, context: Context) { view.remote = remote }

    static func dismantleNSView(_ view: InputView, coordinator: ()) { view.stop() }
}

private func control(_ title: String, icon: String) -> some View {
    HStack(spacing: 8) {
        Image(systemName: icon).frame(width: 15).accessibilityHidden(true)
        Text(title)
    }.fixedSize()
}

struct NoteView: View {
    @EnvironmentObject private var model: LibraryModel
    let note: Note
    let onDelete: () -> Void
    @State private var player: AVAudioPlayer?
    @State private var peaks: [Double] = []
    @State private var duration = 0.0
    @State private var position = 0.0
    @State private var audioError: String?
    @State private var playing = false
    @State private var seeking = false
    private let timer = Timer.publish(every: 0.15, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(note.label).font(.system(size: 32, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Text(note.date, format: .dateTime.day().month(.wide).year().hour().minute())
                            if note.dateIsImport { Text(tr("· Import time", "· Время импорта")) }
                        }
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(mutedCopy)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color(red: 1, green: 0.40, blue: 0.43))
                            .frame(width: 38, height: 36)
                            .background(.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.red.opacity(0.35)))
                    }
                    .buttonStyle(.borderless)
                    .help(note.isTodoist ? tr("Delete task recording", "Удалить запись задачи") : tr("Delete note", "Удалить заметку"))
                    .accessibilityLabel(note.isTodoist ? tr("Delete task recording", "Удалить запись задачи") : tr("Delete note", "Удалить заметку"))
                }
                playback
                if note.isTodoist { todoistDetails }
                else if note.isDiarynchy { diarynchyDetails }
                else {
                    VStack(alignment: .leading, spacing: 10) {
                        sectionTitle(tr("Key points", "Тезисы"), icon: "list.bullet")
                        if let points = note.points, !points.isEmpty {
                            ForEach(Array(points.enumerated()), id: \.offset) { entry in
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Image(systemName: "circle.fill").font(.system(size: 5)).foregroundStyle(accent)
                                        .accessibilityHidden(true)
                                    Text(entry.element).textSelection(.enabled)
                                }
                            }
                        } else if note.points != nil {
                            Text(note.transcript?.isEmpty == false ? tr("Key points unavailable.", "Тезисы недоступны.") : tr("No speech detected.", "В записи не найдено речи."))
                                .foregroundStyle(.secondary)
                        } else if model.processing == note.id {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text(model.processingLabel).foregroundStyle(.secondary)
                            }
                        } else if let failure = note.failure {
                            Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                            if note.serverTerminal != true {
                                let useServer = note.serverHost == nil && model.gatewayHost != nil
                                Button(useServer ? tr("Retry via server", "Повторить через сервер") : tr("Retry", "Повторить")) {
                                    model.retry(note, viaServer: useServer)
                                }.buttonStyle(ConsoleButton())
                            }
                        } else {
                            Text(note.serverHost != nil || model.hasOpenAIKey ? note.status :
                                 tr("Add an OpenAI key in Settings.", "Добавьте ключ OpenAI в настройках."))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !note.isDiarynchy {
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        sectionTitle(tr("Transcript", "Транскрипция"), icon: "text.alignleft")
                        if let transcript = note.transcript, !transcript.isEmpty {
                            Text(transcript).textSelection(.enabled).lineSpacing(5)
                        } else {
                            Text(note.transcript == nil ? tr("Text will appear after processing.", "Текст появится после обработки.") : tr("No speech recognized.", "Речь не распознана."))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
        .task(id: note.id) {
            do {
                let audio = try await model.decoded(note.id)
                guard !Task.isCancelled else { return }
                let next = try AVAudioPlayer(data: audio.wav)
                next.prepareToPlay()
                player = next
                peaks = audio.peaks
                duration = audio.duration
            } catch { if !Task.isCancelled { audioError = error.localizedDescription } }
        }
        .onDisappear { player?.stop() }
        .onReceive(timer) { _ in
            guard let player, !seeking else { return }
            if playing && !player.isPlaying {
                position = duration
                playing = false
            } else if player.isPlaying { position = player.currentTime }
        }
    }

    private var diarynchyDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Diarynchy", icon: "arrow.up.circle")
            if model.processing == note.id {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.processingLabel).foregroundStyle(.secondary)
                }
            } else {
                Text(note.status).foregroundStyle(note.diarynchySentAt != nil ? accent : .secondary)
                if let failure = note.failure {
                    Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                }
                if note.diarynchySentAt == nil && note.diarynchyUSBPending != true {
                    if model.hasDiarynchyToken {
                        Button(tr("Retry upload", "Повторить отправку")) { model.retry(note) }.buttonStyle(ConsoleButton())
                    } else {
                        SettingsLink { Text(tr("Configure webhook in Settings", "Добавить токен в настройках")) }
                    }
                }
            }
        }
    }

    private var todoistDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Todoist Inbox", icon: "checklist")
            if note.taskSent {
                Link(note.taskID == nil ? tr("Open Inbox", "Открыть Inbox") : tr("Open task in Todoist", "Открыть задачу в Todoist"), destination: note.taskLink)
            } else if model.processing == note.id {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.processingLabel)
                }
                .foregroundStyle(.secondary)
            } else if note.todoistHasNoTask == true {
                Text(tr("No task recognized.", "В записи не распознана задача.")).foregroundStyle(.secondary)
            } else if note.serverHost == nil && !model.hasTodoistToken {
                Text(tr("Connect Todoist in Settings.", "Подключите Todoist в настройках приложения.")).foregroundStyle(.secondary)
            } else if note.serverHost == nil && !model.hasOpenAIKey && note.todoist == nil {
                Text(tr("Add an OpenAI key on your Mac to transcribe this recording.", "Добавьте ключ OpenAI на Mac для распознавания записи.")).foregroundStyle(.secondary)
            } else if let failure = note.failure {
                Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                if note.serverTerminal != true {
                    Button(tr("Retry", "Повторить")) { model.retry(note) }.buttonStyle(ConsoleButton())
                }
            } else {
                Text(note.status).foregroundStyle(.secondary)
            }
            if let description = note.taskDescription, !description.isEmpty {
                Text(description).textSelection(.enabled)
            }
        }
    }

    private var playback: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 13) {
                Button {
                    guard let player else { return }
                    if player.isPlaying { player.pause() }
                    else {
                        if position >= duration { player.currentTime = 0; position = 0 }
                        player.play()
                    }
                    playing = player.isPlaying
                } label: {
                    control(playing ? tr("Pause", "Пауза") : tr("Play", "Слушать"), icon: playing ? "pause.fill" : "play.fill")
                }
                .buttonStyle(ConsoleButton(primary: true))
                .disabled(player == nil)

                Canvas { context, size in
                    let baseline = size.height / 2
                    for y in stride(from: 0.0, to: size.height, by: 11) {
                        var line = Path()
                        line.move(to: CGPoint(x: 0, y: y))
                        line.addLine(to: CGPoint(x: size.width, y: y))
                        context.stroke(line, with: .color(accent.opacity(0.12)), lineWidth: 1)
                    }
                    guard !peaks.isEmpty else { return }
                    let step = size.width / Double(peaks.count)
                    for (index, peak) in peaks.enumerated() {
                        let height = max(2, peak * (size.height - 8))
                        let x = Double(index) * step + 1
                        let played = Double(index) / Double(peaks.count) < position / max(0.01, duration)
                        let rect = CGRect(x: x, y: baseline - height / 2, width: max(1, step - 3), height: height)
                        context.fill(Path(roundedRect: rect, cornerRadius: 1.2),
                                     with: .color(accent.opacity(played ? 1 : 0.45)))
                    }
                }
                .frame(height: 52)
                .accessibilityHidden(true)
            }
            if let audioError {
                Text(audioError).foregroundStyle(.secondary)
            } else if player == nil {
                ProgressView().controlSize(.small).accessibilityLabel(tr("Loading audio", "Загрузка записи"))
            } else {
                HStack {
                    Text(time(position)).monospacedDigit()
                    Slider(value: $position, in: 0 ... max(0.01, duration), onEditingChanged: { editing in
                        seeking = editing
                        if !editing { player?.currentTime = position }
                    })
                    .accessibilityLabel(tr("Playback position", "Позиция воспроизведения"))
                    .accessibilityValue(time(position))
                    Text(time(duration)).monospacedDigit()
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(accent.opacity(0.2)))
    }

    private func sectionTitle(_ title: String, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(accent).font(.system(size: 14, weight: .medium))
                .frame(width: 18).accessibilityHidden(true)
            Text(title).font(.system(size: 19, weight: .semibold))
        }.accessibilityAddTraits(.isHeader)
    }

    private func time(_ seconds: Double) -> String {
        let count = Int(seconds)
        return String(format: "%d:%02d", count / 60, count % 60)
    }
}

private struct CityResult: Decodable, Identifiable {
    let id: Int
    let name: String
    let latitude: Double
    let longitude: Double
    let admin1: String?
    let country: String?

    var place: WeatherCity { WeatherCity(name: name, latitude: latitude, longitude: longitude) }
    var region: String {
        [admin1, country].compactMap { $0 }.filter { $0 != name }.joined(separator: ", ")
    }

    static func search(_ name: String) async throws -> [CityResult] {
        struct Results: Decodable { let results: [CityResult]? }
        var url = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        url.queryItems = [
            URLQueryItem(name: "name", value: name), URLQueryItem(name: "count", value: "8"),
            URLQueryItem(name: "language", value: tr("en", "ru")), URLQueryItem(name: "format", value: "json"),
        ]
        var request = URLRequest(url: url.url!)
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Results.self, from: data).results ?? []
    }
}

private struct CherryPreferences: View {
    @ObservedObject var automation: CherryAutomation
    @Environment(\.scenePhase) private var scenePhase
    @State private var enabled = false
    @State private var track = ""

    private var trackValid: Bool {
        track.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || YouTubeLink.url(track) != nil
    }

    var body: some View {
        Form {
            Section(tr("Focus over USB", "Фокус по USB")) {
                Text(tr("Cherry activates Focus and opens your chosen track on the Mac when the timer starts.", "При запуске таймера Cherry включает фокусирование и открывает выбранный трек на Mac.")).font(.callout).foregroundStyle(.secondary)
                Toggle(tr("Enable Cherry automation", "Включить автоматизацию Cherry"), isOn: $enabled)
                SettingsField(tr("YouTube track URL", "Ссылка на трек YouTube"), text: $track, prompt: "https://youtu.be/…")
                if !trackValid { Text(tr("Paste an HTTPS link to a YouTube video or playlist.", "Вставьте HTTPS-ссылку на видео или плейлист YouTube.")).foregroundStyle(.secondary) }
                Button(tr("Save", "Сохранить")) {
                    automation.save(enabled: enabled, track: track)
                    track = automation.track
                }
                .buttonStyle(ConsoleButton(primary: true))
                .disabled(!trackValid || (enabled == automation.enabled && track == automation.track))
                if !automation.message.isEmpty { Text(automation.message).foregroundStyle(.secondary) }
                if !automation.playbackMessage.isEmpty { Text(automation.playbackMessage).foregroundStyle(.secondary) }
                if automation.failed || automation.playbackFailed { Button(tr("Retry", "Повторить"), action: automation.retry) }
            }
            Section(tr("Pause during breaks", "Пауза на время отдыха")) {
                Text(tr("Cherry sends Play/Pause to the current macOS media session.", "Cherry отправляет Play/Pause для медиа, которым сейчас управляет macOS."))
                    .foregroundStyle(.secondary)
                if !automation.hasMediaAccess {
                    Button(tr("Allow media keys", "Разрешить медиаклавиши"), action: automation.requestMediaAccess)
                }
            }
            Section(tr("macOS Shortcuts", "Команды macOS")) {
                Text(tr("Create Cherry Focus On and Cherry Focus Off in Shortcuts. Use Set Focus to enable Do Not Disturb until turned off in the first and disable it in the second.", "Создайте «Cherry Focus On» и «Cherry Focus Off» в приложении «Команды». В каждой добавьте действие «Настроить фокусирование» для режима «Не беспокоить». В первой включите его до выключения, во второй выключите."))
                    .foregroundStyle(.secondary)
                Button(tr("Open Shortcuts", "Открыть «Команды»")) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Shortcuts.app"))
                }
            }
            Section(tr("Background activity", "Фоновая работа")) {
                Text(tr("Launch at login to receive StickS3 commands automatically.", "Автозапуск позволяет принимать команды StickS3 сразу после входа в macOS.")).font(.callout).foregroundStyle(.secondary)
                Toggle(tr("Launch StickS3 Voice at login", "Запускать StickS3 Voice при входе"), isOn: Binding(
                    get: { automation.loginStatus == .enabled || automation.loginStatus == .requiresApproval },
                    set: automation.setLaunchAtLogin
                ))
                if automation.loginStatus == .requiresApproval {
                    Button(tr("Allow in System Settings", "Разрешить в системных настройках")) { SMAppService.openSystemSettingsLoginItems() }
                }
                if !automation.loginMessage.isEmpty { Text(automation.loginMessage).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            enabled = automation.enabled
            track = automation.track
            automation.refreshSystemStatus()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { automation.refreshSystemStatus() }
        }
    }
}

private struct SOSPreferences: View {
    @ObservedObject var automation: SOSAutomation
    @State private var track = ""

    private var trackValid: Bool {
        track.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            YouTubeLink.url(track, allowPlaylist: false) != nil
    }

    var body: some View {
        Form {
            Section(tr("SOS video", "Ролик для SOS")) {
                Text(tr("Press A in SOS to open a YouTube video on your Mac over USB. This does not contact emergency services.", "Кнопка A в SOS открывает выбранное видео YouTube на Mac по USB. Экстренные службы не вызываются.")).font(.callout).foregroundStyle(.secondary)
                SettingsField(tr("YouTube video URL", "Ссылка на ролик YouTube"), text: $track, prompt: "https://youtu.be/…")
                if !trackValid { Text(tr("Paste an HTTPS link to a YouTube video.", "Вставьте HTTPS-ссылку на ролик YouTube.")).foregroundStyle(.secondary) }
                Button(tr("Save", "Сохранить")) {
                    automation.save(track: track)
                    track = automation.track
                }
                .buttonStyle(ConsoleButton(primary: true))
                .disabled(!trackValid || track == automation.track)
                if !automation.message.isEmpty {
                    Text(automation.message).foregroundStyle(.secondary)
                } else if automation.track.isEmpty {
                    Text(tr("Choose the video to open when SOS is triggered over USB.", "Укажите ролик, который откроется при вызове SOS по USB.")).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { track = automation.track }
    }
}

private struct MacRemotePreferences: View {
    @ObservedObject var remote: MacRemote
    let deviceBluetooth: String?

    private var deviceHint: String? {
        switch deviceBluetooth {
        case "off": tr("Open the Mac tile on StickS3.", "На StickS3 откройте плитку Mac.")
        case "starting": tr("StickS3 is starting Bluetooth.", "StickS3 запускает Bluetooth.")
        case "advertising": tr("StickS3 is discoverable.", "StickS3 доступен для поиска по Bluetooth.")
        case "linking", "pin": tr("StickS3 is connecting.", "StickS3 устанавливает Bluetooth-соединение.")
        case "error": tr("Bluetooth failed to start. Restart StickS3.", "StickS3 не смог запустить Bluetooth. Перезагрузите устройство.")
        default: nil
        }
    }

    var body: some View {
        Form {
            Section(tr("StickS3 via Bluetooth", "StickS3 по Bluetooth")) {
                Text(tr("Pair to control this Mac wirelessly. Reset to forget the remote.", "Подключите пульт для управления Mac без USB. Сброс удаляет привязку пульта.")).font(.callout).foregroundStyle(.secondary)
                Text(remote.status).foregroundStyle(.secondary)
                if let deviceHint, !remote.connected {
                    Text(deviceHint).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(remote.candidates) { device in
                    Button {
                        remote.selectDevice(device.id)
                    } label: {
                        HStack {
                            Text(device.name)
                            Spacer()
                            Text(device.id.uuidString.suffix(6)).monospaced().foregroundStyle(.secondary)
                        }
                    }
                }
                HStack {
                    if !remote.connected {
                        Button(tr("Find StickS3", "Найти StickS3"), action: remote.findDevices)
                            .buttonStyle(ConsoleButton(primary: true))
                    }
                    if remote.hasSavedDevice {
                        Button(tr("Reset connection", "Сбросить подключение"), action: remote.forgetDevice)
                    }
                }
            }
            Section(tr("Launcher tiles", "Плитки запуска")) {
                Text(tr("Assign a Mac app to each tile to open it from StickS3.", "Назначьте каждой плитке приложение Mac для запуска с устройства.")).font(.callout).foregroundStyle(.secondary)
                ForEach(remote.appNames.indices, id: \.self) { slot in
                    HStack {
                        Text(remote.appNames[slot].isEmpty ? tr("Empty tile", "Свободная плитка") : remote.appNames[slot])
                        Spacer()
                        Button(tr("Choose…", "Выбрать…")) { remote.chooseApp(slot: slot) }
                        if !remote.appNames[slot].isEmpty {
                            Button(tr("Remove", "Убрать")) { remote.removeApp(slot: slot) }
                        }
                    }
                }
                if !remote.mediaAccess {
                    Button(tr("Allow Play/Pause", "Разрешить Play/Pause"), action: remote.requestMediaAccess)
                }
                if remote.connected || remote.mediaAccess {
                    Button(tr("Test Play/Pause", "Проверить Play/Pause"), action: remote.sendPlayPause)
                }
                if !remote.commandStatus.isEmpty { Text(remote.commandStatus).foregroundStyle(.secondary) }
            }
            Section(tr("Notifications", "Уведомления")) {
                Text(tr("Display Mac banners on StickS3. Reading banners requires Accessibility access.", "Показывает баннеры Mac на экране StickS3. Для чтения нужен универсальный доступ.")).font(.callout).foregroundStyle(.secondary)
                Toggle(tr("Forward new banners to StickS3", "Передавать новые баннеры на StickS3"), isOn: Binding(
                    get: { remote.notices }, set: remote.setNotices
                ))
                if remote.notices {
                    Text(tr("The banner source and title are shared with StickS3.", "На StickS3 передаются источник и заголовок баннера."))
                        .foregroundStyle(.secondary)
                    if remote.accessibility {
                        Button(tr("Test banner", "Проверить баннер"), action: remote.testBanner)
                    } else {
                        Button(tr("Allow Accessibility", "Разрешить универсальный доступ"), action: remote.requestBannerAccess)
                    }
                }
                if !remote.bannerStatus.isEmpty { Text(remote.bannerStatus).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .onAppear { remote.refreshPermissions() }
    }
}

struct PreferencesView: View {
    @State private var selectedTab: Int
    init(initialTab: Int = 0) { _selectedTab = State(initialValue: initialTab) }
    @EnvironmentObject private var model: LibraryModel
    @State private var networks: [WiFiDraft] = []
    @State private var saveFailure = ""
    @State private var location: WeatherCity?
    @State private var cityQuery = ""
    @State private var cityResults: [CityResult] = []
    @State private var cityMessage = ""
    @State private var searching = false
    @State private var deviceKey = ""
    @State private var brightness = 90.0
    @State private var volume = 45.0
    @State private var voiceVolume = 65.0
    @State private var tones = true
    @State private var saving = false
    @State private var testingDevice = false
    @State private var testingSpeaker = false
    @State private var loaded = false
    @State private var macKey = ""
    @State private var checking = false
    @State private var todoistToken = ""
    @State private var checkingTodoist = false
    @State private var diarynchyToken = ""
    @State private var savingDiarynchy = false
    @State private var webhookURL = ""
    @State private var confirmWebhook = false
    @State private var testWebhook = false
    @State private var gatewayHost = ""
    @State private var gatewayCA = ""
    @State private var gatewayMacToken = ""
    @State private var gatewayDeviceToken = ""
    @State private var configuringGateway = false

    private var storedGatewayInput: GatewayProfile? {
        let address = gatewayHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return model.gatewayInput?.host == address ? model.gatewayInput : nil
    }

    private func restoreGatewayFields() {
        guard let saved = model.gatewayInput else { return }
        if gatewayHost.isEmpty { gatewayHost = saved.host }
        if gatewayCA.isEmpty { gatewayCA = saved.ca }
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Form {
                if model.paired {
                    if model.deviceConfig?.networks != nil {
                        wifiSettings
                        weatherSettings
                    } else if loaded {
                        Text(tr("Update firmware to configure networks, weather and TinyAI voice.", "Обновите прошивку для настройки сетей, погоды и голоса TinyAI."))
                            .foregroundStyle(.secondary)
                    }
                    Section(tr("OpenAI for TinyAI", "OpenAI для TinyAI")) {
                Text(tr("Use a device key for direct voice requests over Wi-Fi without a server.", "Ключ на устройстве нужен для голосовых запросов по Wi-Fi без сервера.")).font(.callout).foregroundStyle(.secondary)
                        if let model = model.deviceConfig?.transcriptionModel {
                            LabeledContent(tr("Transcription model", "Модель транскрипции"), value: model)
                        }
                        if let host = model.deviceConfig?.serverHost {
                            LabeledContent(tr("Server", "Сервер"), value: host)
                        } else {
                            SettingsField(tr("StickS3 OpenAI key", "Ключ OpenAI на StickS3"), text: $deviceKey,
                                          prompt: tr("Paste the device API key", "Вставьте API-ключ устройства"), kind: .secret)
                            if model.deviceConfig?.hasKey == true {
                                Text(tr("Key saved on device.", "Ключ сохранён на устройстве.")).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(controlsBusy)
                    Section(tr("Display and audio", "Экран и звук")) {
                Text(tr("Brightness adjusts the backlight. Set alert and voice volumes separately. Status sounds signal events.", "Яркость меняет подсветку. Сигналы и голос TinyAI регулируются отдельно. Звуки статусов отмечают события.")).font(.callout).foregroundStyle(.secondary)
                        LabeledContent(tr("Brightness", "Яркость")) { Slider(value: $brightness, in: 10...100, step: 1) }
                        LabeledContent(tr("Alerts", "Сигналы")) { volumeControl($volume) }
                        Toggle(tr("Status sounds", "Звуки статусов"), isOn: $tones)
                        if model.deviceConfig?.voiceVolume != nil {
                            LabeledContent(tr("TinyAI voice", "Голос TinyAI")) { volumeControl($voiceVolume) }
                        }
                        if let limit = model.deviceConfig?.volumeLimit, limit < volumeMax {
                            Text(tr("Battery power limits volume to \(limit)%.", "От батареи громкость ограничена до \(limit)%."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 12) {
                            soundButton(tr("Test alert", "Проверить сигнал"), voice: false)
                            if model.deviceConfig?.voiceVolume != nil {
                                soundButton(tr("Test voice", "Проверить голос"), voice: true)
                            }
                        }
                        if !model.speakerMessage.isEmpty { Text(model.speakerMessage).foregroundStyle(.secondary) }
                    }
                    .disabled(controlsBusy)
                    Section {
                        Button(tr("Test connection", "Проверить подключение")) {
                            testingDevice = true
                            Task {
                                await model.checkDeviceConnection()
                                testingDevice = false
                            }
                        }.buttonStyle(ConsoleButton()).disabled(saving || testingDevice || testingSpeaker || !loaded || deviceDirty)
                        if deviceDirty { Text(tr("Save changes before testing.", "Сохраните изменения перед проверкой.")).foregroundStyle(.secondary) }
                        if testingDevice { ProgressView().controlSize(.small) }
                        if let api = model.deviceConfig?.api, api.code != nil || (api.status ?? 0) >= 400 {
                            diagnostic(api)
                        }
                    }
                } else {
                    Section {
                        Label(model.connection, systemImage: "cable.connector")
                        if model.canPair && !model.pairing { Button(tr("Pair StickS3", "Сопрячь StickS3"), action: model.pair) }
                    }
                }
            }
            .formStyle(.grouped)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if model.paired { saveBar }
            }
            .tabItem { Label(tr("Device", "Устройство"), systemImage: "cable.connector") }.tag(0)
            Form {
                Section(tr("StickS3 server", "Сервер StickS3")) {
                Text(tr("Process recordings on your own server. Enter its host, CA certificate and separate Mac and StickS3 tokens.", "Собственный сервер обрабатывает записи. Укажите хост, доверенный сертификат CA и отдельные токены для Mac и StickS3.")).font(.callout).foregroundStyle(.secondary)
                    LabeledContent(tr("On Mac", "На Mac"), value: model.gatewayHost ??
                                   (model.gatewayInput == nil ? tr("Waiting for setup", "Ожидает настройки") : tr("Saved", "Данные сохранены")))
                    if model.deviceConfig?.supportsServer == true {
                        LabeledContent(tr("On StickS3", "На StickS3"), value: model.deviceConfig?.serverHost ?? tr("Waiting for setup", "Ожидает настройки"))
                    }
                    if model.pendingCredentials.contains(.gateway) {
                        Button(tr("Restore previous settings from Keychain", "Восстановить прежние настройки из Связки ключей")) {
                            configuringGateway = true
                            Task {
                                await model.restoreGatewayCredentials()
                                configuringGateway = false
                            }
                        }.disabled(configuringGateway || controlsBusy)
                    }
                    SettingsField(tr("IP address or hostname", "IP или имя хоста"), text: $gatewayHost,
                                  prompt: "stick.example.net")
                    SettingsField(tr("CA certificate (PEM)", "Сертификат центра (PEM)"), text: $gatewayCA,
                                  prompt: "-----BEGIN CERTIFICATE-----", kind: .certificate)
                    SettingsField(tr("Mac app token", "Токен приложения Mac"), text: $gatewayMacToken,
                                  prompt: storedGatewayInput == nil ? tr("Paste the Mac token", "Вставьте токен Mac") :
                                    tr("Saved · leave blank to keep", "Сохранён · оставьте пустым, чтобы не менять"), kind: .secret)
                    SettingsField(tr("StickS3 token", "Токен StickS3"), text: $gatewayDeviceToken,
                                  prompt: storedGatewayInput?.deviceToken == nil ? tr("Paste the device token", "Вставьте токен устройства") :
                                    tr("Saved · leave blank to keep", "Сохранён · оставьте пустым, чтобы не менять"), kind: .secret)
                    Button(tr("Save and configure", "Сохранить и настроить")) {
                        configuringGateway = true
                        Task {
                            if await model.configureGateway(hostname: gatewayHost, ca: gatewayCA,
                                                            macToken: gatewayMacToken, deviceToken: gatewayDeviceToken) {
                                gatewayMacToken = ""
                                gatewayDeviceToken = ""
                                deviceKey = ""
                            }
                            configuringGateway = false
                        }
                    }.buttonStyle(ConsoleButton(primary: true))
                        .disabled(configuringGateway || controlsBusy || !model.gatewayLoaded || gatewayHost.isEmpty ||
                                  gatewayCA.isEmpty || (gatewayMacToken.isEmpty && storedGatewayInput == nil))
                    if model.deviceConfig?.supportsServer != true {
                        Text(tr("Connect a paired StickS3 with current firmware.", "Подключите сопряжённый StickS3 с обновлённой прошивкой.")).foregroundStyle(.secondary)
                    }
                    if !model.gatewayMessage.isEmpty { Text(model.gatewayMessage).foregroundStyle(.secondary) }
                }
            }
            .formStyle(.grouped)
            .onAppear(perform: restoreGatewayFields)
            .onChange(of: model.gatewayInput) { _, _ in restoreGatewayFields() }
            .tabItem { Label(tr("Server", "Сервер"), systemImage: "server.rack") }.tag(1)
            Form {
                Section(tr("OpenAI for Diary and Todoist on Mac", "OpenAI для Diary и Todoist на Mac")) {
                Text(tr("Your Mac sends recordings to OpenAI for transcripts, summaries and tasks. Testing uses sample audio.", "Mac отправляет записи в OpenAI для расшифровки, сводок и извлечения задач. Проверка использует тестовое аудио.")).font(.callout).foregroundStyle(.secondary)
                    SettingsField(tr("Mac OpenAI key", "Ключ OpenAI на Mac"), text: $macKey,
                                  prompt: tr("Paste the Mac API key", "Вставьте API-ключ для Mac"), kind: .secret)
                    if model.hasOpenAIKey {
                        Label(tr("Key in Keychain", "Ключ в Связке ключей"), systemImage: "key").foregroundStyle(.secondary)
                    }
                    if model.pendingCredentials.contains(.openAI) {
                        Text(tr("Leave blank and select Save and test to recover your previous key.", "Для переноса прежнего ключа оставьте поле пустым и нажмите «Сохранить и проверить»."))
                            .foregroundStyle(.secondary)
                    }
                    Button(tr("Save and test", "Сохранить и проверить")) {
                        checking = true
                        Task {
                            await model.configureOpenAI(key: macKey)
                            if model.serviceMessage == tr("Key saved in Keychain.", "Ключ сохранён в Связке ключей.") { macKey = "" }
                            checking = false
                        }
                    }.buttonStyle(ConsoleButton(primary: true)).disabled(checking)
                    if !model.serviceMessage.isEmpty { Text(model.serviceMessage).foregroundStyle(.secondary) }
                }
                Section(tr("Test results", "Результаты проверки")) {
                Text(tr("Checks speech recognition and summarization.", "Показывает доступность распознавания речи и создания сводок.")).font(.callout).foregroundStyle(.secondary)
                    LabeledContent(tr("Transcript", "Транскрипция"), value: model.transcriptionCheck)
                    LabeledContent(tr("Key points", "Тезисы"), value: model.summaryCheck)
                    if let api = model.openAIDiagnostic { diagnostic(api) }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("OpenAI", systemImage: "waveform.and.magnifyingglass") }.tag(2)
            Form {
                Section("Todoist Inbox") {
                Text(tr("Use your token to create Todoist Inbox tasks from voice recordings.", "Токен разрешает создавать задачи во входящих Todoist из голосовых записей.")).font(.callout).foregroundStyle(.secondary)
                    SettingsField(tr("Personal Todoist token", "Персональный токен Todoist"), text: $todoistToken,
                                  prompt: tr("Paste your Todoist token", "Вставьте токен Todoist"), kind: .secret)
                    if model.hasTodoistToken {
                        Label(tr("Token in Keychain", "Токен в Связке ключей"), systemImage: "key").foregroundStyle(.secondary)
                    }
                    if model.pendingCredentials.contains(.todoist) {
                        Text(tr("Leave blank and select Save and test to recover your previous token.", "Для переноса прежнего токена оставьте поле пустым и нажмите «Сохранить и проверить»."))
                            .foregroundStyle(.secondary)
                    }
                    Button(tr("Save and test", "Сохранить и проверить")) {
                        checkingTodoist = true
                        Task {
                            if await model.configureTodoist(token: todoistToken) { todoistToken = "" }
                            checkingTodoist = false
                        }
                    }
                    .buttonStyle(ConsoleButton(primary: true))
                    .disabled(checkingTodoist || (todoistToken.isEmpty && !model.hasTodoistToken &&
                                                  !model.pendingCredentials.contains(.todoist)))
                    if !model.todoistMessage.isEmpty { Text(model.todoistMessage).foregroundStyle(.secondary) }
                    Link(tr("Find your token", "Где найти токен"), destination: URL(string: "https://developer.todoist.com/#make-your-first-call")!)
                }
                .disabled(checkingTodoist)
            }
            .formStyle(.grouped)
            .tabItem { Label("Todoist", systemImage: "checklist") }.tag(3)
            Form {
                Section(tr("Diarynchy webhook", "Вебхук Diarynchy")) {
                    Text(tr("To record your thoughts in the Diarynchy AI journal, open the Developers tab in your account. Copy your unique webhook URL first, then your token.", "Чтобы записывать мысли в дневник с ИИ Diarynchy, откройте вкладку Developers в личном кабинете. Сначала скопируйте свой уникальный адрес вебхука, затем токен."))
                        .fixedSize(horizontal: false, vertical: true)
                    Link("diarynchy.com",
                         destination: URL(string: "https://diarynchy.com")!)
                    Text(tr("Use the full webhook URL on app.diarynchy.com or api.diarynchy.com. The URL and token are stored in Keychain and synced to your paired StickS3.", "Вставьте полный адрес вебхука на app.diarynchy.com или api.diarynchy.com. Адрес и токен хранятся в Связке ключей и передаются на сопряжённый StickS3."))
                        .font(.callout).foregroundStyle(.secondary)
                    SettingsField(tr("Webhook URL", "Адрес вебхука"), text: $webhookURL,
                                  prompt: tr("Paste the full URL from Developers", "Вставьте полный адрес из Developers"), kind: .secret).onChange(of: webhookURL) { diarynchyToken = "" }
                    SettingsField(tr("Diarynchy token", "Токен Diarynchy"), text: $diarynchyToken,
                                  prompt: tr("Paste the bearer token", "Вставьте токен без слова Bearer"), kind: .secret)
                    HStack {
                        Button(tr("Test", "Проверить")) { testWebhook = true; confirmWebhook = true }
                        Button(tr("Save", "Сохранить")) { testWebhook = false; confirmWebhook = true }
                    }.disabled(savingDiarynchy || webhookURL.isEmpty || diarynchyToken.isEmpty)
                    .alert(testWebhook ? tr("Send a sample recording?", "Отправить тестовую запись?") : tr("Send pending and future recordings to this address?", "Отправлять накопленные и новые записи на этот адрес?"), isPresented: $confirmWebhook) {
                        Button(tr("Cancel", "Отмена"), role: .cancel) {}
                        Button(tr("Continue", "Продолжить")) {
                            savingDiarynchy = true
                            Task {
                                if await model.configureDiarynchy(url: webhookURL, token: diarynchyToken, test: testWebhook), !testWebhook {
                                    webhookURL = ""
                                    diarynchyToken = ""
                                }
                                savingDiarynchy = false
                            }
                        }
                    }
                    if model.hasDiarynchyToken {
                        Text(model.diarynchyDeviceConfigured ? tr("Configured on Mac and StickS3.", "Настроено на Mac и StickS3.") : tr("Saved on Mac. Waiting for StickS3.", "Сохранено на Mac. Ожидается подключение StickS3."))
                        Button(tr("Disconnect Diarynchy", "Отключить Diarynchy"), role: .destructive) {
                            Task { _ = await model.configureDiarynchy(url: "", token: "", clear: true) }
                        }.disabled(savingDiarynchy)
                    }
                    if model.needsWebhookUpdate { Text(tr("Update firmware to configure the device webhook.", "Обновите прошивку для настройки вебхука на StickS3.")) }
                    if !model.diarynchyMessage.isEmpty {
                        Text(model.diarynchyMessage).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Diarynchy", systemImage: "arrow.up.circle") }.tag(4)
            FirmwareView().tabItem { Label(tr("Firmware", "Прошивка"), systemImage: "arrow.down.circle") }.tag(5)
            CherryPreferences(automation: model.cherry)
                .tabItem { Label("Cherry", systemImage: "timer") }.tag(6)
            SOSPreferences(automation: model.sos)
                .tabItem { Label("SOS", systemImage: "exclamationmark.circle") }.tag(7)
            MacRemotePreferences(remote: model.macRemote, deviceBluetooth: model.deviceConfig?.macBluetooth)
                .tabItem { Label("Mac", systemImage: "display") }.tag(8)
        }
        .frame(height: 540)
        .onAppear { loadDevice() }
        .onChange(of: model.deviceConfig != nil) { _, _ in loadDevice() }
        .onChange(of: model.paired) { _, paired in
            if !paired { loaded = false; networks = []; location = nil; deviceKey = "" }
        }
    }

    private var controlsBusy: Bool { saving || testingDevice || testingSpeaker }
    private var profiles: [WiFiDraft] { networks.filter { !$0.emptyNewRow } }
    private var validNetworks: Bool {
        profiles.allSatisfy(\.valid) && Set(profiles.map { Data($0.ssid.utf8) }).count == profiles.count
    }
    private var deviceDirty: Bool {
        guard let config = model.deviceConfig else { return false }
        let saved = config.networks ?? []
        return profiles.map { Data($0.ssid.utf8) } != saved.map { Data($0.ssid.utf8) } ||
            profiles.contains(where: \.changesPassword) || location != config.location || !deviceKey.isEmpty ||
            Int(brightness) != (config.brightness ?? 90) || Int(volume) != (config.volume ?? 45) ||
            Int(voiceVolume) != (config.voiceVolume ?? 65) || tones != (config.tones ?? true)
    }

    private var saveBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 14) {
                if saving {
                    ProgressView().controlSize(.small)
                    Text(tr("Saving and checking…", "Сохраняю и проверяю…"))
                } else if !validNetworks {
                    Text(tr("Check the Wi-Fi fields above.", "Проверьте поля Wi-Fi выше.")).foregroundStyle(.orange)
                } else if !saveFailure.isEmpty {
                    Text(saveFailure).foregroundStyle(.orange).lineLimit(3)
                } else if deviceDirty {
                    Label(tr("Unsaved changes", "Есть несохранённые изменения"), systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                } else if !model.settingsMessage.isEmpty {
                    Text(model.settingsMessage).font(.callout).lineLimit(3)
                }
                Spacer(minLength: 8)
                Button(tr("Save to StickS3", "Сохранить на StickS3"), action: saveDevice)
                    .accessibilityLabel(tr("Save to StickS3", "Сохранить на StickS3"))
                    .buttonStyle(ConsoleButton(primary: true))
                    .disabled(controlsBusy || !loaded || model.deviceConfig?.networks == nil || !deviceDirty || !validNetworks)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
        .background(.regularMaterial)
    }

    private func saveDevice() {
        guard !controlsBusy, loaded, model.paired, validNetworks, deviceDirty else { return }
        saveFailure = ""
        saving = true
        let edits = profiles.map(\.edit)
        Task {
            let saved = await model.configure(networks: edits, location: location,
                                              key: deviceKey, brightness: Int(brightness),
                                              volume: Int(volume), voiceVolume: Int(voiceVolume), tones: tones)
            if saved, loaded, let confirmed = model.deviceConfig?.networks {
                deviceKey = ""
                networks = confirmed.map { WiFiDraft(ssid: $0.ssid, saved: $0) }
            } else if !saved {
                saveFailure = model.settingsMessage
            }
            saving = false
        }
    }

    private var wifiSettings: some View {
        Section(tr("Wi-Fi · 2.4 GHz", "Wi-Fi · 2,4 ГГц")) {
                Text(tr("Save up to eight networks for wireless use. Replace password updates the selected network.", "Сохраните до восьми сетей для работы без USB. Замена пароля обновляет выбранную сеть.")).font(.callout).foregroundStyle(.secondary)
            if let active = model.deviceConfig?.activeSSID {
                Label(active, systemImage: "wifi").foregroundStyle(.mint)
            } else {
                Label(model.deviceConfig?.wifiMessage ?? tr("Waiting for device…", "Ожидаю устройство…"), systemImage: model.deviceConfig?.wifiConnected == true ? "wifi" : "wifi.slash").foregroundStyle(.secondary)
            }
            if let saved = model.deviceConfig?.networks {
                Label(tr("Saved on StickS3", "На StickS3 сохранено") + " · " + String(saved.count),
                      systemImage: "checkmark.circle")
                if deviceDirty {
                    Text(tr("Additions and deletions take effect after you save to StickS3.", "Добавление и удаление сетей вступят в силу после сохранения на StickS3."))
                        .font(.callout).foregroundStyle(.orange)
                }
            }
            WiFiRows(networks: $networks)
            if networks.contains(where: \.emptyNewRow) {
                Text(tr("Empty new rows are skipped when saving.", "Пустая новая строка не сохранится.")).font(.caption)
            }
            if !validNetworks {
                Text(tr("Use unique network names up to 32 bytes. Enter 8–63 ASCII characters for secured networks.", "Имена сетей должны быть уникальны и занимать до 32 байт. Пароль для защищённой сети — 8–63 символа ASCII."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button {
                networks.append(WiFiDraft(ssid: ""))
            } label: { control(tr("Add network", "Добавить сеть"), icon: "plus") }
            .buttonStyle(ConsoleButton())
            .disabled(networks.count >= 8 || networks.contains(where: \.emptyNewRow))
        }
        .disabled(!loaded || controlsBusy)
    }

    private var weatherSettings: some View {
        Section(tr("StickS3 weather", "Погода на StickS3")) {
                Text(tr("Choose a city for the Open-Meteo forecast on the Info screen.", "Выберите город для прогноза Open-Meteo на экране Info.")).font(.callout).foregroundStyle(.secondary)
            if let location {
                LabeledContent(tr("City", "Город")) {
                    HStack(spacing: 10) {
                        Text(location.name)
                        Button(tr("Remove", "Убрать")) { self.location = nil }.buttonStyle(.borderless)
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 12) {
                SettingsField(tr("Search cities", "Найти город"), text: $cityQuery,
                              prompt: tr("City name", "Введите название города")).onSubmit(searchCities)
                Button(tr("Search", "Найти"), action: searchCities).buttonStyle(ConsoleButton())
                    .disabled(searching || cityQuery.trimmingCharacters(in: .whitespacesAndNewlines).count < 2)
            }
            if searching { ProgressView().controlSize(.small) }
            if !cityMessage.isEmpty { Text(cityMessage).foregroundStyle(.secondary) }
            ForEach(cityResults) { result in
                Button {
                    location = result.place
                    cityResults = []
                    cityMessage = ""
                    cityQuery = ""
                } label: {
                    HStack {
                        Text(result.name)
                        Spacer()
                        Text(result.region).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(ConsoleButton())
            }
            Link(tr("Open-Meteo data", "Данные Open-Meteo"), destination: URL(string: "https://open-meteo.com/")!)
                .font(.caption)
        }
        .disabled(!loaded || controlsBusy)
    }

    private func searchCities() {
        let name = cityQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !searching, name.count >= 2 else { return }
        searching = true
        cityMessage = ""
        cityResults = []
        Task {
            defer { searching = false }
            do {
                cityResults = try await CityResult.search(name)
                if cityResults.isEmpty { cityMessage = tr("No cities found.", "Города не найдены.") }
            } catch { cityMessage = tr("City search unavailable.", "Поиск городов недоступен.") }
        }
    }

    private var volumeMax: Int { model.deviceConfig?.volumeMax ?? 70 }

    private func volumeControl(_ value: Binding<Double>) -> some View {
        HStack(spacing: 10) {
            Slider(value: value, in: 0...Double(volumeMax), step: 1)
            Text("\(Int(value.wrappedValue))%")
                .monospacedDigit().frame(width: 38, alignment: .trailing)
        }
    }

    private func soundButton(_ title: String, voice: Bool) -> some View {
        Button {
            testingSpeaker = true
            Task {
                await model.testSpeaker(voice: voice)
                testingSpeaker = false
            }
        } label: { control(title, icon: voice ? "waveform" : "speaker.wave.2") }
        .buttonStyle(ConsoleButton())
        .disabled(controlsBusy || !loaded || deviceDirty || (voice ? voiceVolume == 0 : !tones || volume == 0))
    }

    private func diagnostic(_ value: APIDiagnostic) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(value.details).font(.caption.monospaced()).textSelection(.enabled)
            Button(tr("Copy diagnostics", "Скопировать диагностику")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value.details, forType: .string)
            }
        }
    }

    private func loadDevice() {
        guard !loaded, let config = model.deviceConfig else { return }
        networks = (config.networks ?? []).map { WiFiDraft(ssid: $0.ssid, saved: $0) }
        location = config.location
        brightness = Double(config.brightness ?? 90)
        volume = Double(config.volume ?? 45)
        voiceVolume = Double(config.voiceVolume ?? 65)
        tones = config.tones ?? true
        loaded = true
    }
}
