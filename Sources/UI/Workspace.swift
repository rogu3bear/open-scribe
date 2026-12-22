import SwiftUI
import AppKit
import AVFoundation

enum Editor: Identifiable {
    case settings, title, name(Int), line(Turn), confirmDelete, retry, personalNotes, microphone
    var id: String {
        switch self {
        case .settings: "settings"
        case .title: "title"
        case .name(let n): "name-\(n)"
        case .line(let t): t.id.uuidString
        case .confirmDelete: "delete"
        case .retry: "retry"
        case .personalNotes: "personalNotes"
        case .microphone: "microphone"
        }
    }
}

struct Workspace: View {
    @Bindable var studio: Studio
    @AppStorage("scribeTheme") private var theme: ScribeTheme = .plum
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var palette: Palette {
        Palette(theme: theme, dark: scheme == .dark, highContrast: contrast == .increased)
    }
    @State var editor: Editor?
    @State private var dropping = false

    var body: some View {
        NavigationSplitView {
            IndexView(studio: studio, editor: $editor)
                .navigationSplitViewColumnWidth(min: 200, ideal: 244, max: 340)
        } detail: {
            VStack(spacing: 0) {
                if let problem = studio.issue {
                    banner(problem, symbol: "exclamationmark.triangle.fill", tint: palette.status(.systemOrange)) { studio.issue = nil }
                }
                if let notice = studio.notice {
                    banner(notice, symbol: "info.circle", tint: palette.quiet) { studio.notice = nil }
                }
                if studio.recording || studio.starting {
                    Recording(studio: studio)
                } else if let meeting = studio.selected {
                    Reader(studio: studio, meeting: meeting, editor: $editor)
                } else {
                    StartPage(studio: studio, editor: $editor)
                }
                if studio.busy {
                    HStack(spacing: 12) {
                        ProgressView(value: studio.progress).progressViewStyle(.linear)
                            .frame(width: 160).accessibilityLabel("Progress")
                        Text(studio.work).fontWeight(.medium).monospacedDigit().lineLimit(1)
                        Spacer()
                        if studio.canCancel {
                            Button("Cancel", action: studio.cancel)
                                .keyboardShortcut(".", modifiers: .command).help("Cancel (⌘.)")
                        }
                    }
                    // Same size and edges as the player bar it replaces.
                    .frame(minHeight: 36).padding(.horizontal, 32).padding(.vertical, 12)
                    .background(palette.panel).overlay(alignment: .top) { Divider() }
                }
            }
            .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(palette.ink)
            .background(palette.paper)
            .onChange(of: studio.issue) { announce(studio.issue) }
            .onChange(of: studio.notice) { announce(studio.notice) }
            .navigationTitle("Open Scribe")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("New Meeting", systemImage: "square.and.pencil") { studio.select(nil) }
                        .help("New meeting (⌘N)").disabled(studio.locked)
                    Button("Import Recording", systemImage: "square.and.arrow.down", action: studio.chooseFile)
                        .help("Import recording (⌘O)").disabled(studio.locked)
                }
            }
            .overlay {
                if dropping && !studio.locked {
                    RoundedRectangle(cornerRadius: 14).strokeBorder(palette.accent, lineWidth: 3).padding(8)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(minWidth: 920, minHeight: 640)
        .focusedSceneValue(\.scribeEditor, studio.locked || editor != nil ? nil : $editor)
        .tint(palette.accent)
        .environment(\.palette, palette)
        .dropDestination(for: URL.self) { urls, _ in
            guard !studio.locked, editor == nil, urls.count == 1, let url = urls.first else { return false }
            studio.bringIn(url)
            return true
        } isTargeted: { dropping = $0 }
        .sheet(item: $editor) { item in
            EditSheet(studio: studio, item: item)
                .environment(\.palette, palette).tint(palette.accent)
                .onAppear { studio.editing = true }
                .onDisappear { studio.editing = false }
        }
    }

    private func banner(_ text: String, symbol: String, tint: Color, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Button(action: dismiss) {
                Image(systemName: "xmark").foregroundStyle(palette.quiet)
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Dismiss message").help("Dismiss message")
        }
        .padding(.horizontal, 28).padding(.vertical, 9).foregroundStyle(palette.ink)
        .background(palette.panel).overlay(alignment: .bottom) { Divider() }
    }

    // Banners appear away from the focused control, so read them out.
    private func announce(_ text: String?) {
        if let text { AccessibilityNotification.Announcement(text).post() }
    }
}

private struct IndexView: View {
    @Environment(\.palette) private var palette
    @Bindable var studio: Studio
    @Binding var editor: Editor?

    var body: some View {
        let visibleMeetings = studio.searchResults
        List(selection: Binding<UUID?>(
            get: { studio.selectedID },
            set: { if let id = $0, id != studio.selectedID { studio.select(id) } }
        )) {
            Section {
                if visibleMeetings.isEmpty {
                    Text(studio.meetings.isEmpty ? "No meetings yet" : "No matching meetings")
                        .foregroundStyle(palette.quiet)
                }
                ForEach(visibleMeetings) { meeting in
                    MeetingLabel(meeting: meeting, isSelected: studio.selectedID == meeting.id)
                        .padding(.vertical, 5)
                        .tag(meeting.id)
                        .help(meeting.title)
                }
            } header: {
                HStack {
                    Text("Meetings")
                    if !studio.meetings.isEmpty {
                        Text("\(visibleMeetings.count)").monospacedDigit()
                            .accessibilityLabel("\(visibleMeetings.count) meetings shown")
                    }
                }.foregroundStyle(palette.quiet)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) {
            MeetingSearch(text: $studio.search)
                .frame(height: 28)
                .padding(.horizontal, 10).padding(.vertical, 8)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Button { editor = .settings } label: {
                    Label("Settings…", systemImage: "gearshape")
                }.buttonStyle(.borderless)
                Spacer()
            }.foregroundStyle(palette.quiet).padding(.horizontal, 16).padding(.vertical, 12)
        }
        .disabled(studio.locked)
    }
}

// Keep field text and the cancel control on the same opaque native surface
// when the sidebar switches between active and inactive materials.
private struct MeetingSearch: NSViewRepresentable {
    @Binding var text: String

    final class Field: NSSearchField {
        override var allowsVibrancy: Bool { false }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { text.wrappedValue = field.stringValue }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = "Search meetings"
        field.setAccessibilityLabel("Search meetings")
        field.delegate = context.coordinator
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.text = $text
        field.isEnabled = context.environment.isEnabled
        if field.stringValue != text { field.stringValue = text }
    }
}

private struct MeetingLabel: View {
    let meeting: Meeting
    let isSelected: Bool
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.palette) private var palette

    var body: some View {
        let label = prominence == .increased ? Color.primary : palette.ink
        VStack(alignment: .leading, spacing: 4) {
            Text(meeting.title).fontWeight(.medium).lineLimit(2)
            HStack {
                Text(meeting.date, format: .dateTime.month(.abbreviated).day().year())
                Spacer()
                Text(meeting.duration > 0 ? clockText(meeting.duration) : "Audio")
                    .monospacedDigit()
            }.font(.caption).foregroundStyle(isSelected ? label : palette.quiet)
        }.foregroundStyle(label)
    }
}

private struct StartPage: View {
    @Environment(\.palette) private var palette
    @Bindable var studio: Studio
    @Binding var editor: Editor?
    var body: some View {
        GeometryReader { bounds in
            ScrollView {
                form.frame(maxWidth: .infinity, minHeight: bounds.size.height)
            }.scrollBounceBehavior(.basedOnSize)
        }
    }

    private var form: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform")
                        .font(.system(size: 24, weight: .medium)).foregroundStyle(palette.accent)
                        .accessibilityHidden(true)
                    Text("New Meeting").pageTitle(24).accessibilityAddTraits(.isHeader)
                }
                TextField("Meeting title (automatic if blank)", text: $studio.title)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 16) {
                    GridRow {
                        Text("Audio source")
                        Picker("Audio source", selection: $studio.source) {
                            ForEach(AudioSource.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }.labelsHidden().fixedSize()
                    }
                    GridRow {
                        Text("Microphone")
                        MicrophoneChoice(studio: studio)
                    }
                    GridRow {
                        Text("Transcription")
                        Button { editor = .settings } label: {
                            HStack(spacing: 7) {
                                Text(Locale.current.localizedString(forIdentifier: studio.language) ?? studio.language)
                                Text("·")
                                Text(studio.people == 0 ? "Detect speakers" : "\(studio.people) speaker\(studio.people == 1 ? "" : "s")")
                                Image(systemName: "chevron.right").font(.caption)
                            }.foregroundStyle(palette.accent).multilineTextAlignment(.leading)
                        }.buttonStyle(.plain).help("Change language and speaker count")
                    }
                }
                VStack(spacing: 10) {
                    Button(action: studio.start) {
                        Label("Start recording", systemImage: "record.circle")
                            .font(.system(size: 14, weight: .semibold)).frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).controlSize(.extraLarge)
                    Text(studio.source == .microphone ? "Let everyone know before you start recording." :
                        studio.compareInputs ? "Automatic compares microphones and records Mac audio. Ask everyone before recording." :
                        "Mac audio can include other apps. Ask everyone before recording.")
                        .font(.callout).multilineTextAlignment(.center).foregroundStyle(palette.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }.padding(.top, 6)
                Divider()
                HStack(spacing: 7) {
                    Button("Import recording…", systemImage: "square.and.arrow.down", action: studio.chooseFile)
                        .buttonStyle(.borderless)
                    Text("or drop audio or video here").foregroundStyle(palette.quiet)
                }.frame(maxWidth: .infinity)
            }.frame(maxWidth: 420).disabled(studio.locked)
            Spacer(minLength: 24)
            Label("Audio and transcripts stay on this Mac", systemImage: "lock")
                .font(.callout).foregroundStyle(palette.quiet).padding(.bottom, 23)
        }
        .padding(.horizontal, 32)
    }
}

struct MicrophoneChoice: View {
    @Bindable var studio: Studio

    var body: some View {
        let options = studio.microphones.eligible
        let initial = options.first?.name ?? "No mic"
        let automatic = studio.source == .automatic ? "Automatic" : "Preferred"
        Picker("Microphone", selection: $studio.pinnedInput) {
            Text(automatic + " · " + initial).tag(nil as Microphones.Input?)
            ForEach(options, id: \.id) { input in
                Text("Only · " + input.name).tag(Optional(input))
            }
            if let pinned = studio.pinnedInput, !options.contains(pinned) {
                Text("Disconnected · " + pinned.name).tag(Optional(pinned))
            }
        }
        .labelsHidden()
        .help("Automatic starts with the Mac’s selected microphone when available. Using a Bluetooth mic can affect headphone sound. Choose Only to keep one microphone fixed.")
        .onAppear { studio.refreshInputs() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            studio.refreshInputs()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            studio.refreshInputs()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            studio.refreshInputs()
        }
    }
}

private struct Recording: View {
    @Environment(\.palette) private var palette
    @Bindable var studio: Studio
    var body: some View {
        let signal = studio.signal
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(studio.selected?.title ?? "Meeting").pageTitle(23).lineLimit(1)
                    Spacer()
                    Label(studio.starting ? "Preparing audio…" : signal.noAudio ? "No audio coming in" : "Recording",
                          systemImage: signal.noAudio ? "exclamationmark.triangle" : "record.circle.fill")
                        .font(.headline).foregroundStyle(studio.starting ? palette.quiet : palette.status(.systemRed))
                    Text(clockText(studio.elapsed)).font(.title2).monospacedDigit()
                }
                SoundStrip(values: studio.meter).accessibilityHidden(true).frame(height: 36)
                if studio.recording {
                    let alert = signal.mic.lost || signal.mic == .waiting || signal.muted
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) { status(signal, alert) }.fixedSize()
                        VStack(alignment: .leading, spacing: 4) { status(signal, alert) }
                    }
                }
            }.padding(20)
            Divider()
            if studio.recording {
                HStack(spacing: 0) {
                    LiveTurns(live: studio.live, interrupted: signal.noAudio)
                    Divider()
                    LivePeople(live: studio.live).frame(width: 214).background(palette.panel)
                }
                Divider()
                HStack {
                    Text("Speaker labels may change after recording.").foregroundStyle(palette.quiet)
                    Spacer()
                    Button(action: { studio.stop() }) {
                        Label("Stop and transcribe", systemImage: "stop.fill")
                    }.buttonStyle(.borderedProminent).controlSize(.large).fixedSize()
                }.padding(16)
            } else { Spacer() }
        }
    }

    @ViewBuilder private func status(_ signal: RecordingStatus, _ alert: Bool) -> some View {
        Label(studio.micLabel, systemImage: alert ? "mic.slash" : "mic.fill")
            .foregroundStyle(alert ? palette.status(.systemOrange) : palette.quiet)
            .lineLimit(1).truncationMode(.middle)
        if signal.mac != .off {
            Label(signal.macLabel, systemImage: signal.mac.lost ? "speaker.slash" : "speaker.wave.2.fill")
                .foregroundStyle(signal.mac.lost ? palette.status(.systemOrange) : palette.quiet)
        }
    }
}
