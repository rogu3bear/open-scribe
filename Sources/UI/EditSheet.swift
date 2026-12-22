import SwiftUI

// Label the editable AXTextArea itself, including when embedded in a scroll view.
private struct MeetingTextEditor: NSViewRepresentable {
    let label: String
    @Binding var text: String

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            text.wrappedValue = editor.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.font = .preferredFont(forTextStyle: .body)
        editor.textColor = .textColor
        editor.backgroundColor = .textBackgroundColor
        editor.textContainerInset = NSSize(width: 2, height: 5)
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        editor.setAccessibilityLabel(label)
        editor.isEditable = context.environment.isEnabled
        if editor.string != text && !editor.hasMarkedText() { editor.string = text }
    }
}

struct EditSheet: View {
    @Environment(\.palette) private var palette
    @AppStorage("scribeTheme") private var theme: ScribeTheme = .plum
    @Bindable var studio: Studio
    let item: Editor
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""
    @State private var voice = 0
    private var cleaned: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch item {
            case .microphone:
                Text("Microphone details").font(.title2.weight(.semibold))
                if let report = studio.selected?.microphoneReport {
                    microphoneDetails(report)
                }
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            case .settings:
                Text("Settings").font(.title2.weight(.semibold))
                Picker("Accent color", selection: $theme) {
                    ForEach(ScribeTheme.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                Divider()
                Text("Startup and meetings").font(.headline)
                StartupSettings()
                Divider()
                Text("Speech").font(.headline)
                preferences
                Divider()
                Text("Apple Intelligence").font(.headline)
                Text(Intelligence.availability ?? "On-device meeting notes are available.")
                Text("Meetings are saved in your Mac’s Application Support folder.").foregroundStyle(palette.quiet)
                HStack {
                    Button("Show library") { NSWorkspace.shared.open(studio.library.root) }
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).disabled(studio.busy)
                }
            case .retry:
                Text("Transcribe recording").font(.title2.weight(.semibold))
                preferences
                if studio.selected?.turns.isEmpty == false {
                    Text("A successful run replaces the transcript, speaker edits and generated notes. A copy of the previous version stays with the original audio.")
                }
                actions("Transcribe", disabled: studio.busy) { studio.process() }
            case .title:
                Text("Rename meeting").font(.title2.weight(.semibold))
                TextField("Meeting name", text: $value).textFieldStyle(.roundedBorder)
                actions("Save", disabled: cleaned.isEmpty) { studio.update { $0.title = cleaned } }
            case .personalNotes:
                Text("My notes").font(.title2.weight(.semibold))
                MeetingTextEditor(label: "Personal meeting notes", text: $value)
                    .frame(height: 220).padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                Text("These notes are saved with the meeting and included in Markdown exports.")
                    .foregroundStyle(palette.quiet)
                actions("Save") { studio.update { $0.personalNotes = cleaned.isEmpty ? nil : cleaned } }
            case .name(let number):
                Text("Name speaker \(number + 1)").font(.title2.weight(.semibold))
                TextField("Name", text: $value).textFieldStyle(.roundedBorder)
                if let suggestion = studio.suggestions[number] {
                    Text("Heard “\(suggestion)” in an introduction. Check the name before saving.")
                        .foregroundStyle(palette.quiet)
                }
                Text("This changes every turn by this speaker in this meeting.").foregroundStyle(palette.quiet)
                editsNotice
                actions("Save") {
                    studio.update {
                        $0.names[number] = cleaned.isEmpty ? nil : cleaned
                        $0.notes = ""
                    }
                }
            case .line(let turn):
                Text("Edit at \(clockText(turn.start))").font(.title2.weight(.semibold))
                if let meeting = studio.selected {
                    Picker("Speaker", selection: $voice) {
                        ForEach(studio.speakerIDs, id: \.self) { id in Text(meeting.name(id)).tag(id) }
                        Text("New speaker").tag((studio.speakerIDs.last ?? -1) + 1)
                    }
                }
                MeetingTextEditor(label: "Transcript text at \(clockText(turn.start))", text: $value)
                    .frame(height: 150).padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                if let original = turn.original {
                    Button("Restore original words") { value = original }
                }
                editsNotice
                actions("Save", disabled: cleaned.isEmpty) {
                    studio.update { $0.correct(turn.id, text: cleaned, voice: voice) }
                    studio.speakerFilter = nil
                }
            case .confirmDelete:
                Text("Move meeting to Trash?").font(.title2.weight(.semibold))
                Text("The saved audio, transcript and notes for “\(studio.selected?.title ?? "")” will move together. Imported source files outside the library stay in place.")
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Move to Trash", role: .destructive) { dismiss(); studio.remove() }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(30).frame(width: 460).background(palette.panel).foregroundStyle(palette.ink)
        .onAppear {
            switch item {
            case .line(let turn): value = turn.text; voice = turn.voice
            case .name(let n): value = studio.selected?.names[n] ?? studio.suggestions[n] ?? ""
            case .title: value = studio.selected?.title ?? ""
            case .personalNotes: value = studio.selected?.personalNotes ?? ""
            case .retry: if let language = studio.selected?.language { studio.language = language }
            default: break
            }
        }.interactiveDismissDisabled(studio.busy)
    }

    @ViewBuilder private func microphoneDetails(_ report: MicrophoneReport) -> some View {
        let enough = report.voiceWindows >= 20
        VStack(spacing: 10) {
            if let frames = report.bluetoothFrames {
                detail("Bluetooth mic", time(frames))
            }
            detail("Voice clarity estimate", enough
                ? (Double(report.clearWindows) / Double(report.voiceWindows)).formatted(.percent.precision(.fractionLength(0)))
                : "Too little speech")
            detail("Very quiet speech", time(report.quietWindows * MeetingMix.frames))
            detail("Possible clipping", time(report.clippedFrames))
            Divider()
            detail("Missing audio", time(report.missingFrames))
            detail("Covered by another mic", time(report.coveredFrames))
            detail("Mic changes", report.switches.formatted())
            if report.switches > 0 {
                detail("Improvements confirmed", report.verified.formatted())
                detail("Automatic corrections", report.reversals.formatted())
            }
        }.monospacedDigit()
        Text("Clarity estimates how much voice-like sound had a steady pitch, low noise and enough volume. It can’t tell whether every word was audible.")
            .foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
    }

    private func detail(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text(value).foregroundStyle(palette.quiet)
        }.accessibilityElement(children: .combine)
    }

    private func time(_ frames: Int) -> String {
        if frames == 0 { return "None" }
        if frames < 48 { return "<1 ms" }
        if frames < 48000 { return "\(frames / 48) ms" }
        return (Double(frames) / 48000).formatted(.number.precision(.fractionLength(1))) + " s"
    }

    @ViewBuilder private var editsNotice: some View {
        if studio.selected?.notes.isEmpty == false {
            Text("Saving clears generated notes so you can recreate them with the correction.").foregroundStyle(palette.quiet)
        }
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Language", selection: $studio.language) {
                ForEach(Array(Set(studio.languages + [studio.language])).sorted(), id: \.self) { locale in
                    Text(Locale.current.localizedString(forIdentifier: locale) ?? locale).tag(locale)
                }
            }.disabled(studio.busy)
            if studio.installed.contains(studio.language) {
                Label("Speech model installed on this Mac", systemImage: "checkmark.circle")
                    .foregroundStyle(palette.status(.systemGreen))
            } else if !studio.languages.isEmpty {
                Button("Download speech language from Apple") { studio.installLanguage() }.disabled(studio.busy)
            } else {
                Text("Checking available speech languages…").foregroundStyle(palette.quiet)
            }
            if studio.busy { ProgressView(studio.work).controlSize(.small) }
            Picker("Speakers", selection: $studio.people) {
                Text("Detect automatically").tag(0)
                ForEach(1...8, id: \.self) { Text("\($0)").tag($0) }
            }.disabled(studio.busy)
            Text("A known count can help separate similar voices. Short replies and overlapping speech may need correction.")
                .foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func actions(_ label: String, disabled: Bool = false, perform: @escaping () -> Void) -> some View {
        HStack {
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(studio.busy)
            Button(label) { dismiss(); perform() }.keyboardShortcut(.defaultAction).disabled(disabled)
        }
    }
}
