import AppKit
import SessionDropCore
import SwiftUI

/// Actions the popover asks of the app (settings window, quit, close).
public struct PopoverActions {
    public var openSettings: () -> Void
    public var quit: () -> Void
    public var close: () -> Void

    public init(openSettings: @escaping () -> Void = {}, quit: @escaping () -> Void = {}, close: @escaping () -> Void = {}) {
        self.openSettings = openSettings
        self.quit = quit
        self.close = close
    }
}

struct RowFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The popover (docs/design.md §1): search, tabs, groups by machine, received files.
/// System colours and controls only (design §9).
public struct PopoverRootView: View {
    @Bindable var model: AppModel
    let drag: DragState
    let actions: PopoverActions
    var onHeight: (CGFloat) -> Void
    @FocusState private var searchFocused: Bool
    @State private var contentHeight: CGFloat = 120

    public static let width: CGFloat = 400
    static let minHeight: CGFloat = 140
    static let maxHeight: CGFloat = 560
    static let chrome: CGFloat = 112 // search + tabs + footer + dividers

    public init(model: AppModel, drag: DragState, actions: PopoverActions, onHeight: @escaping (CGFloat) -> Void = { _ in }) {
        self.model = model
        self.drag = drag
        self.actions = actions
        self.onHeight = onHeight
    }

    private var scrollHeight: CGFloat {
        min(max(contentHeight, PopoverRootView.minHeight - PopoverRootView.chrome),
            PopoverRootView.maxHeight - PopoverRootView.chrome)
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let p = model.pending { pendingBar(p) }
            ScrollView {
                Group {
                    switch model.tab {
                    case .sessions: SessionsContent(model: model, drag: drag, actions: actions)
                    case .received: ReceivedContent(model: model)
                    }
                }
                .padding(.vertical, 6)
                .background(GeometryReader { g in Color.clear.preference(key: ContentHeightKey.self, value: g.size.height) })
            }
            .frame(height: scrollHeight)
            Divider()
            footer
        }
        .frame(width: PopoverRootView.width)
        .coordinateSpace(name: "popover")
        .onPreferenceChange(ContentHeightKey.self) { h in
            contentHeight = h
            onHeight(min(max(h, PopoverRootView.minHeight - PopoverRootView.chrome),
                         PopoverRootView.maxHeight - PopoverRootView.chrome) + PopoverRootView.chrome
                     + (model.pending == nil ? 0 : 36))
        }
        .onPreferenceChange(RowFramesKey.self) { drag.rowFrames = $0 }
        .onChange(of: model.popoverOpen) { _, open in if open { searchFocused = true } }
        .onChange(of: model.announcement) { _, text in
            if let text { AccessibilityNotification.Announcement(text).post() }
        }
        .onAppear { searchFocused = true }
        .background(shortcuts)
    }

    // MARK: header / footer

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(tr("Търсене", "Search"), text: Binding(get: { model.list.query }, set: { model.list.query = $0 }))
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityLabel(tr("Търсене на сесия", "Search sessions"))
                    .onKeyPress(.upArrow) { model.list.moveSelection(-1); return .handled }
                    .onKeyPress(.downArrow) { model.list.moveSelection(1); return .handled }
                    .onKeyPress(.return, phases: .down) { press in
                        let option = press.modifiers.contains(.option)
                        Task { await model.enter(option: option) }
                        return .handled
                    }
                    .onKeyPress(.escape) { handleEscape(); return .handled }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))

            Picker("", selection: Binding(get: { model.tab }, set: { model.selectTab($0) })) {
                Text(tr("Сесии", "Sessions")).tag(PopoverTab.sessions)
                Text(model.received.tabTitle).tag(PopoverTab.received)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel(tr("Раздел", "Tab"))
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 8)
    }

    private var footer: some View {
        HStack {
            Spacer()
            Menu {
                Button(tr("Настройки…", "Settings…")) { actions.openSettings() }
                Button(tr("Изход от SessionDrop", "Quit SessionDrop")) { actions.quit() }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(tr("Меню", "Menu"))
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func pendingBar(_ p: PendingContent) -> some View {
        HStack {
            Image(systemName: "tray.and.arrow.down")
            Text(p.barText)
            Spacer()
            Button(tr("Отмени", "Undo")) { model.cancelPending() }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.12))
    }

    func handleEscape() {
        if model.escape() == .closePopover { actions.close() }
    }

    /// ⌘1…⌘9 ("Постави") and ⌥⌘1…⌥⌘9 ("Изпрати"), ⌘, for settings: invisible buttons.
    private var shortcuts: some View {
        ZStack {
            ForEach(1...9, id: \.self) { n in
                Button("") { Task { await model.shortcut(n, option: false) } }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
                Button("") { Task { await model.shortcut(n, option: true) } }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: [.command, .option])
            }
            Button("") { actions.openSettings() }.keyboardShortcut(",", modifiers: .command)
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }
}

// MARK: - sessions

struct SessionsContent: View {
    @Bindable var model: AppModel
    let drag: DragState
    let actions: PopoverActions

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.list.emptyState {
            case .noMachines:
                VStack(alignment: .leading, spacing: 8) {
                    Text(tr("Няма добавени машини", "No machines added"))
                    Button(tr("Добави машина", "Add a machine")) { actions.openSettings() }
                }
                .padding(.horizontal, 12)
            case .noMatches:
                Text(tr("Няма съвпадения", "No matches")).foregroundStyle(.secondary).padding(.horizontal, 12)
            case .none:
                ForEach(model.list.groups) { g in MachineGroupView(model: model, drag: drag, group: g) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MachineGroupView: View {
    @Bindable var model: AppModel
    let drag: DragState
    let group: MachineGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(group.name).font(.headline)
                Spacer()
                if let stale = group.staleText {
                    Text(stale).font(.caption).foregroundStyle(.secondary)
                }
                if group.showRetry {
                    Button(tr("Опитай пак", "Try again")) { Task { await model.retry(group.name) } }
                        .controlSize(.small)
                        .accessibilityLabel(tr("Опитай пак: \(group.name)", "Try again: \(group.name)"))
                }
            }
            .padding(.horizontal, 12)

            if let msg = group.message { statusLine(msg) }

            ForEach(group.rows) { RowView(model: model, drag: drag, row: $0) }

            if !group.background.isEmpty {
                Button {
                    model.list.toggleBackground(group.name)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: group.backgroundExpanded ? "chevron.down" : "chevron.right").font(.caption)
                        Text(group.backgroundTitle)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .accessibilityLabel(tr("Фонови сесии, \(group.background.count), \(group.backgroundExpanded ? "разгъната" : "свита")",
                                       "Background sessions, \(group.background.count), \(group.backgroundExpanded ? "expanded" : "collapsed")"))
                if group.backgroundExpanded {
                    ForEach(group.background) { RowView(model: model, drag: drag, row: $0) }
                }
            }
        }
    }

    @ViewBuilder
    private func statusLine(_ msg: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if group.status == .installing || group.status == .connecting { ProgressView().controlSize(.small) }
                Text(msg).foregroundStyle(.secondary)
                Spacer()
                switch group.status {
                case .noHelper:
                    Button(tr("Инсталирай", "Install")) { Task { await model.install(group.name) } }
                case .helperOld:
                    Button(tr("Обнови", "Update")) { Task { await model.install(group.name) } }
                case .setupQuestion:
                    Button(tr("Не сега", "Not now")) { Task { await model.answerSetup(group.name, run: false) } }
                    Button(tr("Изпълни", "Run")) { Task { await model.answerSetup(group.name, run: true) } }
                default:
                    EmptyView()
                }
            }
            if group.status == .setupQuestion {
                Text(tr("Добавя блок в CLAUDE.md и ред в git excludes", "Adds a block to CLAUDE.md and a line to the git excludes")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
    }
}

struct RowView: View {
    @Bindable var model: AppModel
    let drag: DragState
    let row: SessionRow
    @State private var note = ""

    private var selected: Bool { model.list.selectedRow?.id == row.id && drag.targetRowID == nil }
    /// A row with a result keeps the selection in the system's unemphasized colour: red and orange
    /// text must stay readable, which they are not on the accent fill.
    private var accentSelected: Bool { selected && model.feedback(for: row.id) == nil }
    private var isTarget: Bool { drag.targetRowID == row.id }
    private var defaultAction: DeliverAction { model.settings.dropAction }

    var body: some View {
        let feedback = model.feedback(for: row.id)
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(row.title).font(.body.weight(.semibold))
                if row.isRemote { Text("remote").foregroundStyle(.secondary) }
                Spacer()
                if let n = row.shortcut { Text("⌘\(n)").foregroundStyle(.secondary) }
            }
            Text(row.subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .help(row.fullPath)
            if let f = feedback {
                FeedbackView(feedback: f) { Task { await model.retryLast(row) } }
            } else if isTarget {
                let a = drag.optionHeld ? DeliveryPlanner.other(defaultAction) : defaultAction
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 1) {
                        stateBadge
                        Text(row.plan(a).text).foregroundStyle(row.plan(a).isWarning ? Color.orange : Color.secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Text(a == .paste ? tr("Пусни: Постави", "Drop: Paste") : tr("Пусни: Изпрати", "Drop: Send")).font(.callout.weight(.semibold))
                }
            } else if model.noteRowID == row.id {
                noteField
            } else {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        stateBadge
                        let p = row.plan(defaultAction)
                        Text(p.text).foregroundStyle(p.isWarning ? Color.orange : Color.secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button(tr("Изпрати", "Send")) { model.noteRowID = row.id; note = "" }
                        .buttonStyle(.bordered).controlSize(.small)
                        .accessibilityLabel(tr("Изпрати до \(row.title)", "Send to \(row.title)"))
                    Button(tr("Постави", "Paste")) { Task { await model.activate(row, action: .paste) } }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .accessibilityLabel(tr("Постави в \(row.title)", "Paste into \(row.title)"))
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(accentSelected ? Color(nsColor: .selectedContentBackgroundColor)
                                                          : (selected ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor) : Color.clear)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: isTarget ? 2 : 0))
        .background(RoundedRectangle(cornerRadius: 8).fill(isTarget ? Color.accentColor.opacity(0.12) : Color.clear))
        .padding(.horizontal, 6)
        .foregroundStyle(accentSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .background(GeometryReader { g in
            Color.clear.preference(key: RowFramesKey.self, value: [row.id: g.frame(in: .named("popover"))])
        })
        .contentShape(Rectangle())
        .onTapGesture { model.list.selectedID = row.id }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.accessibilityLabel(action: defaultAction))
        .accessibilityValue(row.fullPath)
        .accessibilityAction(named: tr("Постави", "Paste")) { Task { await model.activate(row, action: .paste) } }
        .accessibilityAction(named: tr("Изпрати", "Send")) { Task { await model.activate(row, action: .send) } }
    }

    private var stateBadge: some View {
        Label(row.stateText, systemImage: row.stateSymbol).labelStyle(.titleAndIcon).lineLimit(1)
    }

    private var noteField: some View {
        HStack {
            TextField(tr("Бележка (по избор)", "Note (optional)"), text: $note)
                .textFieldStyle(.roundedBorder)
                .onSubmit { send() }
                .onKeyPress(.escape) { model.noteRowID = nil; return .handled }
            Button(tr("Изпрати", "Send")) { send() }.buttonStyle(.borderedProminent)
        }
    }

    private func send() {
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { await model.activate(row, action: .send, note: n.isEmpty ? nil : n) }
    }
}

struct FeedbackView: View {
    let feedback: RowFeedback
    let retry: () -> Void

    private var color: Color {
        switch feedback.tone {
        case .primary: return .primary
        case .secondary: return .secondary
        case .orange: return .orange
        case .red: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                if feedback.busy { ProgressView().controlSize(.small) }
                if let s = feedback.symbol { Image(systemName: s) }
                Text(feedback.text).lineLimit(2)
                Spacer()
                if feedback.canRetry { Button(tr("Опитай пак", "Try again"), action: retry).controlSize(.small) }
            }
            .foregroundStyle(color)
            if let p = feedback.progress { ProgressView(value: p).progressViewStyle(.linear) }
            if let d = feedback.detail { Text(d).font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - received

struct ReceivedContent: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.received.isEmpty {
                Text(tr("Няма получени файлове", "No received files")).foregroundStyle(.secondary).padding(.horizontal, 12)
            } else {
                ForEach(model.received.groups) { g in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(g.title).font(.headline).padding(.horizontal, 12)
                        ForEach(g.entries) { ReceivedRow(model: model, entry: $0) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ReceivedRow: View {
    @Bindable var model: AppModel
    let entry: ReceivedEntry

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "doc").frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).fontWeight(entry.seen ? .regular : .bold).lineLimit(1).truncationMode(.middle)
                Text("\(SizeText.format(entry.size)) · \(AgeText.ago(entry.createdAt, now: model.list.now))")
                    .font(.caption).foregroundStyle(.secondary)
                if let n = entry.note, !n.isEmpty { Text(n).font(.caption).foregroundStyle(.secondary) }
                if case let .failed(why) = entry.status {
                    Label(errorText(why), systemImage: "xmark.octagon").font(.caption).foregroundStyle(.red)
                }
                if let w = entry.warning {
                    Label(w, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            trailing
        }
        .padding(.horizontal, 12).padding(.vertical, 2)
        .onDrag {
            if entry.canDragOut, let p = entry.localPath, let prov = NSItemProvider(contentsOf: URL(fileURLWithPath: p)) {
                return prov
            }
            return NSItemProvider()
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch entry.status {
        case .pending:
            Button(tr("Свали · \(SizeText.format(entry.size))", "Download · \(SizeText.format(entry.size))")) { Task { await model.download(entry.id) } }
        case .downloading:
            VStack(alignment: .trailing, spacing: 2) {
                Text(tr("Сваляне…", "Downloading…")).font(.caption).foregroundStyle(.secondary)
                ProgressView().progressViewStyle(.linear).frame(width: 90)
            }
        case .failed:
            Button(tr("Опитай пак", "Try again")) { Task { await model.download(entry.id) } }
        case .done:
            Button(tr("Покажи във Finder", "Show in Finder")) { if let p = entry.localPath { Notifier.reveal([p]) } }
                .accessibilityLabel(tr("Покажи във Finder: \(entry.name)", "Show in Finder: \(entry.name)"))
        }
    }
}
