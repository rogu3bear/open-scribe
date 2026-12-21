import SwiftUI
import AppKit

struct Reader: View {
    @Environment(\.palette) private var palette
    @FocusState private var searching: Bool
    @State private var findRequested = false
    @Bindable var studio: Studio
    let meeting: Meeting
    @Binding var editor: Editor?
    @State private var follow = true
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private var current: UUID? {
        let index = meeting.turns.partitionPoint(at: studio.playhead)
        guard index > 0 else { return nil }
        let turn = meeting.turns[index - 1]
        return studio.playhead < turn.end ? turn.id : nil
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.frame(maxWidth: readingWidth).frame(maxWidth: .infinity)
            if !meeting.warning.isEmpty {
                HStack {
                    Label(meeting.warning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(palette.status(.systemOrange))
                    if let gaps = meeting.gaps, !gaps.isEmpty {
                        Menu("Go to gap") {
                            ForEach(gaps.indices, id: \.self) { index in
                                Button(gaps[index].description) { studio.seek(gaps[index].start) }
                            }
                        }.fixedSize().disabled(studio.busy)
                    }
                }
                .padding(.horizontal, 28).padding(.bottom, 14)
                .frame(maxWidth: readingWidth, alignment: .leading).frame(maxWidth: .infinity)
            }
            if meeting.turns.isEmpty {
                Spacer()
                VStack(spacing: 15) {
                    Image(systemName: "waveform").font(.system(size: 31)).foregroundStyle(palette.accent)
                    Text(studio.busy ? "Working on your meeting" : "No transcript yet").font(.title2.weight(.semibold))
                    if !studio.busy {
                        Text(meeting.recovered == true ? "Play the recovered audio or choose a language to transcribe it."
                             : "Choose the recording language and try again.").foregroundStyle(palette.quiet)
                        Button("Transcription options") { editor = .retry }.buttonStyle(.borderedProminent)
                    }
                }.frame(maxWidth: .infinity)
                Spacer()
            } else {
                let visibleTurns = studio.visibleTurns
                controls.frame(maxWidth: readingWidth).frame(maxWidth: .infinity)
                Divider()
                if studio.notesPage {
                    notes
                } else if visibleTurns.isEmpty {
                    ContentUnavailableView {
                        Label("No matching passages", systemImage: "magnifyingglass")
                    } description: {
                        Text("Try different words or choose another speaker.")
                    } actions: {
                        Button("Clear Filters") {
                            studio.find = ""
                            studio.speakerFilter = nil
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    transcript(visibleTurns)
                }
            }
            if !studio.busy { player }
        }
        .id(meeting.id)
        .focusedSceneValue(\.findTranscript, meeting.turns.isEmpty || editor != nil ? nil : $findRequested)
        .onChange(of: findRequested) { _, requested in
            guard requested else { return }
            studio.notesPage = false
            searching = true
            findRequested = false
        }
    }

    private let readingWidth: CGFloat = 770

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 9) {
                Button { editor = .title } label: {
                    Text(meeting.title).pageTitle(24).lineLimit(2).multilineTextAlignment(.leading)
                }.buttonStyle(.plain).help("Rename meeting").accessibilityAddTraits(.isHeader)
                HStack(spacing: 9) {
                    Text(meeting.date, format: .dateTime.month(.wide).day().year().hour().minute())
                    if meeting.duration > 0 { Text("·"); Text(clockText(meeting.duration)).monospacedDigit() }
                    if !studio.speakerIDs.isEmpty {
                        Text("·")
                        Text("\(studio.speakerIDs.count) speaker\(studio.speakerIDs.count == 1 ? "" : "s")")
                    }
                }.font(.subheadline).foregroundStyle(palette.quiet)
            }
            Spacer(minLength: 0)
            if !meeting.turns.isEmpty && !studio.notesPage {
                CopyTranscript { meeting.transcript }
            }
        }
        .padding(.horizontal, 28).padding(.top, 24).padding(.bottom, 18).disabled(studio.busy)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                actions.disabled(studio.busy)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        Menu {
            Button("Copy transcript") {
                if !CopyTranscript.write(meeting.transcript, to: .general) { NSSound.beep() }
            }.disabled(meeting.turns.isEmpty)
            Button("Save as text…") { studio.export("txt") }.disabled(meeting.turns.isEmpty)
            Button("Save as Markdown…") { studio.export("md") }.disabled(meeting.turns.isEmpty)
            Button("Save subtitles…") { studio.export("srt") }.disabled(meeting.turns.isEmpty)
            Divider()
            Button("Show audio in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([studio.library.file(meeting, meeting.source)])
            }
        } label: { Label("Export", systemImage: "square.and.arrow.up") }.fixedSize()
        Menu {
            Button("Rename meeting…") { editor = .title }
            Button("Transcribe again…") { editor = .retry }
            if meeting.microphoneReport != nil {
                Button("Microphone details…") { editor = .microphone }
            }
            Divider()
            Button("Move to Trash…", role: .destructive) { editor = .confirmDelete }
        } label: { Image(systemName: "ellipsis").frame(width: 24, height: 16) }.menuIndicator(.hidden).fixedSize().accessibilityLabel("Meeting actions").help("Meeting actions")
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                pages
                Spacer(minLength: 12)
                filters
            }
            VStack(alignment: .leading, spacing: 10) {
                pages
                filters
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, 28).padding(.bottom, 14)
    }

    private var pages: some View {
        Picker("Meeting view", selection: $studio.notesPage) {
            Text("Transcript").tag(false)
            Text("Notes").tag(true)
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
    }

    private var filters: some View {
        HStack(spacing: 12) {
            if !studio.notesPage {
                Picker("Speaker", selection: $studio.speakerFilter) {
                    Text("All speakers").tag(nil as Int?)
                    ForEach(studio.speakerIDs, id: \.self) { voice in
                        Text(speakerLabel(voice)).tag(Optional(voice))
                    }
                }.labelsHidden().frame(idealWidth: filterWidth, maxWidth: filterWidth)
                    .help(studio.speakerFilter.map(speakerLabel) ?? "All speakers")
                    .accessibilityValue(studio.speakerFilter.map(speakerLabel) ?? "All speakers")
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(palette.quiet)
                    TextField("Find words", text: $studio.find).textFieldStyle(.plain)
                        .focused($searching)
                        .onExitCommand { studio.find = ""; searching = false }
                    if !studio.find.isEmpty {
                        Button { studio.find = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("Clear filter").help("Clear filter")
                    }
                }.frame(width: 126).padding(7).background(palette.panel, in: RoundedRectangle(cornerRadius: 7))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(searching ? Color(nsColor: .keyboardFocusIndicatorColor) : Color(nsColor: .separatorColor),
                                          lineWidth: searching ? 3 : 1)
                            .allowsHitTesting(false)
                    }
            }
        }
    }

    private func speakerLabel(_ voice: Int) -> String {
        guard let name = meeting.names[voice] else { return meeting.name(voice) }
        return "\(voice + 1) · \(name)"
    }

    private var filterWidth: CGFloat {
        guard let voice = studio.speakerFilter else { return 130 }
        let label = speakerLabel(voice) as NSString
        let width = label.size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
        return min(300, max(130, ceil(width) + 48))
    }

    private func transcript(_ visibleTurns: [Turn]) -> some View {
        GeometryReader { proxy in
            let stacked = proxy.size.width < 610 || (Array(meeting.names.values) + studio.suggestions.values.map { $0 + "?" }).contains { name in
                let label = name as NSString
                return label.size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).width > 83
            }
            turns(visibleTurns, stacked: stacked)
        }
    }

    private func turns(_ visibleTurns: [Turn], stacked: Bool) -> some View {
        let activeID = current
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(visibleTurns) { turn in
                        row(turn, highlighted: activeID == turn.id, stacked: stacked).id(turn.id)
                    }
                    Text("Speaker labels are estimates. Select a name to rename a speaker or the pencil to edit a passage.")
                        .font(.callout).foregroundStyle(palette.quiet).padding(14).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 8).padding(.horizontal, 14)
                    .frame(maxWidth: readingWidth).frame(maxWidth: .infinity)
            }
            .onChange(of: activeID) { _, new in
                if studio.playing, follow, let new {
                    withAnimation(reducedMotion ? nil : .easeOut(duration: 0.22)) { scroll.scrollTo(new, anchor: .center) }
                }
            }
        }
    }

    private func row(_ turn: Turn, highlighted: Bool, stacked: Bool) -> some View {
        let color = palette.voice(turn.voice)
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 7))
                             : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        let metadata = stacked ? AnyLayout(HStackLayout(spacing: 12))
                               : AnyLayout(VStackLayout(alignment: .leading, spacing: 7))
        return HStack(alignment: .top, spacing: 14) {
            layout {
                metadata {
                    Button { editor = .name(turn.voice) } label: {
                        HStack(spacing: 7) {
                            Text("\(turn.voice + 1)").font(.system(size: 11, weight: .bold))
                                .frame(width: 22, height: 22).foregroundStyle(color).background(palette.badgeFill, in: Circle())
                            Text(studio.suggestions[turn.voice].map { $0 + "?" } ?? meeting.name(turn.voice))
                                .foregroundStyle(.primary).fontWeight(.medium).lineLimit(2)
                        }.foregroundStyle(palette.ink)
                    }.help(studio.suggestions[turn.voice].map { "Review suggested name · " + $0 }
                           ?? "Rename \(meeting.name(turn.voice)) throughout this meeting")
                    .accessibilityHint(studio.suggestions[turn.voice] == nil ? "Rename speaker" : "Review suggested name")
                    Button { studio.seek(turn.start, play: true) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: highlighted && studio.playing ? "waveform" : "play.fill").font(.caption2)
                            Text(clockText(turn.start)).monospacedDigit().fixedSize()
                        }.foregroundStyle(highlighted ? palette.ink : palette.quiet).font(.callout)
                            .fontWeight(highlighted ? .semibold : .regular)
                    }.accessibilityLabel("Play from \(clockText(turn.start))").help("Play this turn")
                }.frame(width: stacked ? nil : 112, alignment: .leading)
                VStack(alignment: .leading, spacing: 5) {
                    passage(turn.text).readingText().textSelection(.enabled)
                        .frame(maxWidth: 550, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if turn.original != nil { Text("Edited").font(.caption).foregroundStyle(palette.quiet) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Button { editor = .line(turn) } label: {
                Image(systemName: "pencil").foregroundStyle(palette.quiet).frame(width: 24, height: 24)
            }.accessibilityLabel("Edit turn at \(clockText(turn.start))").help("Edit text or reassign this turn")
        }
        .buttonStyle(.plain).disabled(studio.busy)
        .padding(.horizontal, 14).padding(.vertical, 14)
        .background(highlighted ? palette.activeFill : .clear, in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .leading) {
            if highlighted { Capsule().fill(palette.accent).frame(width: 3).padding(.vertical, 12) }
        }
    }

    private func passage(_ words: String) -> Text {
        guard !studio.find.isEmpty else { return Text(words) }
        var marked = AttributedString(words)
        var start = words.startIndex
        while let hit = words.range(of: studio.find, options: .caseInsensitive,
                                    range: start..<words.endIndex, locale: .current),
              !hit.isEmpty, let range = Range(hit, in: marked) {
            marked[range].backgroundColor = palette.searchFill
            marked[range].underlineStyle = .single
            start = hit.upperBound
        }
        return Text(marked)
    }

    private var notes: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("My notes").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { editor = .personalNotes } label: {
                        Label(meeting.personalNotes == nil ? "Add notes" : "Edit notes", systemImage: "square.and.pencil")
                    }.disabled(studio.locked)
                }
                if let text = meeting.personalNotes {
                    Text(text).readingText().textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 550, alignment: .leading)
                }
                Divider()
                Text("Apple Intelligence").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if !meeting.notes.isEmpty {
                    Text(meeting.notes).readingText().textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 550, alignment: .leading)
                    Text("Generated with Apple Intelligence. Check the transcript before relying on these notes.")
                        .foregroundStyle(palette.quiet)
                } else {
                    Text("Summarize the discussion, decisions and follow-up tasks on this Mac.")
                        .foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
                }
                if let reason = Intelligence.availability {
                    Label(reason, systemImage: "info.circle").foregroundStyle(palette.quiet)
                } else if !studio.busy {
                    Button { studio.process(notesOnly: true) } label: {
                        Label(meeting.notes.isEmpty ? "Generate notes" : "Regenerate notes", systemImage: "sparkles")
                    }.buttonStyle(.borderedProminent)
                }
                if !meeting.notes.isEmpty {
                    Button("Copy notes") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(meeting.notes, forType: .string)
                    }
                }
            }.padding(28).frame(maxWidth: readingWidth, alignment: .leading).frame(maxWidth: .infinity)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var player: some View {
        HStack(spacing: 15) {
            Button { studio.seek(studio.playhead - 10) } label: { Image(systemName: "gobackward.10").font(.title2) }
                .accessibilityLabel("Back 10 seconds").help("Back 10 seconds")
            Button(action: studio.playOrPause) {
                Image(systemName: studio.playing ? "pause.fill" : "play.fill").font(.system(size: 16))
                    .frame(width: 32, height: 32).foregroundStyle(palette.ink)
            }.accessibilityLabel(studio.playing ? "Pause" : "Play").help(studio.playing ? "Pause" : "Play")
            Text(clockText(studio.playhead)).font(.callout).monospacedDigit()
            GeometryReader { proxy in
                SoundStrip(values: meeting.levels, progress: studio.playhead / max(0.001, meeting.duration))
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
                        studio.seek(min(1, max(0, gesture.location.x / proxy.size.width)) * meeting.duration)
                    })
                    .accessibilityElement().accessibilityLabel("Seek recording")
                    .accessibilityValue(clockText(studio.playhead))
                    .accessibilityAdjustableAction { direction in
                        studio.seek(studio.playhead + (direction == .increment ? 5 : -5))
                    }
            }.frame(height: 36)
            Text(clockText(meeting.duration)).font(.callout).monospacedDigit().foregroundStyle(palette.quiet)
            Menu {
                Picker("Playback speed", selection: Binding(get: { studio.speed }, set: {
                    studio.speed = $0
                    studio.seek(studio.playhead)
                })) {
                    ForEach([0.75, 1, 1.25, 1.5, 2] as [Float], id: \.self) { rate in
                        Text("\(rate.formatted())×").tag(rate)
                    }
                }.pickerStyle(.inline).labelsHidden()
            } label: { Text("\(studio.speed.formatted())×").monospacedDigit().frame(width: 40) }
                .fixedSize().help("Playback speed").accessibilityLabel("Playback speed")
                .accessibilityValue("\(studio.speed.formatted()) times")
            Button { follow.toggle() } label: {
                Image(systemName: follow ? "text.line.first.and.arrowtriangle.forward" : "text.alignleft")
                    .foregroundStyle(follow ? palette.accent : palette.quiet)
            }.accessibilityLabel("Follow playback")
                .accessibilityValue(follow ? "On" : "Off")
                .help(follow ? "Stop following playback" : "Follow playback")
                .disabled(meeting.turns.isEmpty || studio.notesPage)
        }
        .buttonStyle(.plain).padding(.horizontal, 32).padding(.vertical, 12)
        .background(palette.panel).overlay(alignment: .top) { Divider() }
    }
}

private extension Array where Element == Turn {
    func partitionPoint(at time: Double) -> Int {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if self[mid].start <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}
