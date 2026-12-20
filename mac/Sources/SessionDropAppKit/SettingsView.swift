import AppKit
import SessionDropCore
import SwiftUI

/// Settings window (design §8): a grouped Form, 520 pt wide, resizable; changes apply at once and persist.
public struct SettingsView: View {
    @Bindable var model: AppModel
    var settings: SettingsModel { model.settings }
    let loginItem: LoginItemControlling
    let onHotkeyChange: () -> Void
    @State private var newAlias = ""
    @State private var addError: String?
    @State private var selectedMachine: String?
    @State private var recording = false
    @State private var monitor: Any?
    @State private var templateText: String
    @State private var loginError: String?
    @State private var diagnosticsCopied = false
    @ObservedObject private var updater = Updater.shared

    public init(model: AppModel, loginItem: LoginItemControlling, onHotkeyChange: @escaping () -> Void = {}) {
        self.model = model
        self.loginItem = loginItem
        self.onHotkeyChange = onHotkeyChange
        _templateText = State(initialValue: model.settings.template)
    }

    public var body: some View {
        Form {
            Section(tr("Машини", "Machines")) {
                if settings.machines.isEmpty {
                    Text(tr("Добави SSH псевдоним на машина, на която работи Claude Code. Необходими са запис в ~/.ssh/config на този Mac, вход без въпрос за парола (ключ или ssh-agent) и Claude Code на машината. При първата връзка SessionDrop качва там своя helper в ~/.local/bin/sessiondrop.", "Add the SSH alias of a machine that runs Claude Code. You need an entry in ~/.ssh/config on this Mac, login without a password prompt (key or ssh-agent) and Claude Code on the machine. On the first connection SessionDrop uploads its helper to ~/.local/bin/sessiondrop."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(settings.machines, id: \.self) { m in
                    HStack {
                        Text(m)
                        Spacer()
                        Text(statusText(m)).foregroundStyle(.secondary)
                        Button {
                            settings.removeMachine(m)
                            Task { await model.settingsChanged() }
                        } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(tr("Премахни \(m)", "Remove \(m)"))
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { selectedMachine = m }
                    .listRowBackground(selectedMachine == m ? Color.accentColor.opacity(0.15) : Color.clear)
                }
                HStack {
                    TextField(tr("SSH псевдоним", "SSH alias"), text: $newAlias).onSubmit(add)
                    Button(tr("Добави", "Add"), action: add)
                }
                if let e = addError { Text(e).foregroundStyle(.red) }
                HStack {
                    Button(installTitle) { if let m = selectedMachine { Task { await model.install(m) } } }
                        .disabled(selectedMachine == nil)
                    Button(tr("Изпълни sessiondrop setup", "Run sessiondrop setup")) { if let m = selectedMachine { Task { await model.answerSetup(m, run: true) } } }
                        .disabled(selectedMachine == nil)
                }
            }
            Section(tr("Пускане", "Drop")) {
                Picker(tr("При пускане върху ред", "When dropped on a row"), selection: Binding(get: { settings.dropAction }, set: { settings.dropAction = $0 })) {
                    Text(tr("Постави", "Paste")).tag(DeliverAction.paste)
                    Text(tr("Изпрати", "Send")).tag(DeliverAction.send)
                }
                HStack {
                    Text(tr("Глобален hotkey", "Global hotkey"))
                    Spacer()
                    Text(recording ? tr("Натисни комбинация…", "Press a key combination…") : (settings.hotkey?.display ?? "—")).foregroundStyle(.secondary)
                    Button(recording ? tr("Отказ", "Cancel") : tr("Запиши", "Record")) { recording ? stopRecording() : startRecording() }
                    Button(tr("Изчисти", "Clear")) { settings.setHotkey(nil); onHotkeyChange() }.disabled(settings.hotkey == nil)
                }
                if settings.hotkeyConflict {
                    Label(tr("Комбинацията е заета", "The key combination is taken"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            Section(tr("Получени", "Received")) {
                HStack {
                    Text(tr("Папка за получени", "Folder for received files"))
                    Spacer()
                    Text(settings.receiveFolder).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Button(tr("Избери…", "Choose…"), action: chooseFolder)
                }
            }
            Section(tr("Общи", "General")) {
                Toggle(tr("Пускане при вход", "Launch at login"), isOn: Binding(get: { settings.launchAtLogin }, set: setLogin))
                if let e = loginError { Text(tr("Не успя: \(e)", "Failed: \(e)")).foregroundStyle(.red) }
                Toggle(tr("Автоматична проверка за обновления", "Automatically check for updates"),
                       isOn: Binding(get: { updater.automaticallyChecksForUpdates }, set: { updater.automaticallyChecksForUpdates = $0 }))
                    .disabled(!updater.isConfigured)
                HStack {
                    Button(tr("Копирай диагностика", "Copy diagnostics"), action: copyDiagnostics)
                    if diagnosticsCopied { Text(tr("Копирано", "Copied")).foregroundStyle(.secondary) }
                }
            }
            Section(tr("Съобщение", "Message")) {
                VStack(alignment: .leading) {
                    Text(tr("Шаблон на съобщението", "Message template"))
                    TextEditor(text: $templateText)
                        .font(.body.monospaced())
                        .frame(height: 90)
                        .onChange(of: templateText) { _, t in settings.setTemplate(t) }
                    if let e = settings.templateError { Text(e).foregroundStyle(.red) }
                }
                Button(tr("Върни по подразбиране", "Reset to default")) {
                    settings.resetTemplate()
                    templateText = settings.template
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: SettingsView.minSize.width, maxWidth: .infinity,
               minHeight: SettingsView.minSize.height, maxHeight: .infinity)
    }

    /// The window opens at `defaultSize` and can be resized down to `minSize`.
    public static let minSize = NSSize(width: 520, height: 420)
    public static let defaultSize = NSSize(width: 520, height: 780)

    private var installTitle: String {
        if let m = selectedMachine, case .helperOld = model.list.machine(m)?.status { return tr("Обнови sessiondrop", "Update sessiondrop") }
        return tr("Инсталирай sessiondrop", "Install sessiondrop")
    }

    private func statusText(_ m: String) -> String {
        switch model.list.machine(m)?.status {
        case .connected?: return tr("Свързана", "Connected")
        case .noHelper?: return tr("Няма sessiondrop", "No sessiondrop")
        case .helperOld?: return tr("sessiondrop е стар", "sessiondrop is outdated")
        case .connecting?, .installing?, .setupQuestion?: return tr("Свързване…", "Connecting…")
        default: return tr("Няма връзка", "No connection")
        }
    }

    private func add() {
        do {
            try settings.addMachine(newAlias)
            newAlias = ""
            addError = nil
            Task { await model.settingsChanged() }
        } catch {
            addError = "\(error)"
        }
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        if p.runModal() == .OK, let u = p.url {
            settings.setReceiveFolder(u.path)
            Task { await model.restartAll() }
        }
    }

    private func setLogin(_ on: Bool) {
        do {
            try loginItem.set(on)
            settings.launchAtLogin = on
            loginError = nil
        } catch {
            loginError = "\(error.localizedDescription)"
            settings.launchAtLogin = loginItem.isEnabled
        }
    }

    // hotkey recorder: the next key press with at least one of ⌃⌥⌘; Esc cancels
    private func startRecording() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { stopRecording(); return nil }
            let f = e.modifierFlags
            var mods: UInt32 = 0
            if f.contains(.control) { mods |= Hotkey.control }
            if f.contains(.option) { mods |= Hotkey.option }
            if f.contains(.shift) { mods |= Hotkey.shift }
            if f.contains(.command) { mods |= Hotkey.cmd }
            let hk = Hotkey(keyCode: UInt32(e.keyCode), modifiers: mods)
            if hk.isValid {
                settings.setHotkey(hk)
                onHotkeyChange()
                stopRecording()
            }
            return nil
        }
    }

    private func stopRecording() {
        recording = false
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
    }

    private func copyDiagnostics() {
        let info = Bundle.main.infoDictionary
        let text = Diagnostics.report(appVersion: info?["CFBundleShortVersionString"] as? String ?? "dev",
                                      build: info?["CFBundleVersion"] as? String ?? "-",
                                      os: ProcessInfo.processInfo.operatingSystemVersionString,
                                      language: UILanguage.current, dropAction: settings.dropAction,
                                      updaterOn: updater.isConfigured && updater.automaticallyChecksForUpdates,
                                      machines: model.list.machines)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        diagnosticsCopied = true
    }
}
