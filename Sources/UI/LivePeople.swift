import SwiftUI

private struct VoiceMark: View {
    @Environment(\.palette) private var palette
    let person: LiveTranscript.Person

    var body: some View {
        HStack(spacing: 8) {
            Text("\(person.id + 1)").font(.callout.bold()).monospacedDigit()
                .frame(width: 24, height: 24)
                .background(palette.voice(person.id).opacity(0.12), in: Circle())
                .accessibilityHidden(true)
            Text(person.label).font(.headline).lineLimit(2)
            if person.name != nil {
                Image(systemName: "questionmark.circle").help("Suggested from a spoken introduction")
                    .accessibilityLabel("Suggested name")
            }
        }.foregroundStyle(palette.voice(person.id))
    }
}

struct LivePeople: View {
    @Environment(\.palette) private var palette
    let live: LiveTranscript
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Speakers").font(.headline)
                Spacer()
                Text("\(live.people.count)").monospacedDigit().foregroundStyle(palette.quiet)
            }.padding(16)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if live.people.isEmpty {
                        Text("Speakers appear as they talk.").foregroundStyle(palette.quiet).padding(.horizontal, 16)
                    }
                    ForEach(live.people) { person in
                        VStack(alignment: .leading, spacing: 9) {
                            VoiceMark(person: person)
                            HStack {
                                Text("Talk \(clockText(person.seconds))").accessibilityLabel("Talk time \(clockText(person.seconds))")
                                Spacer()
                                Text(person.words == 1 ? "1 word" : "\(person.words) words")
                            }.monospacedDigit()
                            HStack {
                                Text("Confidence")
                                Spacer()
                                Text(person.confidence.map { "\($0)%" } ?? "Learning").monospacedDigit()
                            }.font(.callout).foregroundStyle(palette.quiet)
                        }
                        .padding(16)
                        .background(live.turns.last?.voice == person.id ? palette.activeFill : Color.clear)
                        .accessibilityElement(children: .combine)
                        Divider()
                    }
                }
            }
            Text("Confidence estimates voice similarity. Names are suggestions.")
                .font(.caption).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true).padding(16)
        }
    }
}

struct LiveTurns: View {
    @Environment(\.palette) private var palette
    let live: LiveTranscript
    let interrupted: Bool
    @State private var follow = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                ViewThatFits {
                    Text("Live transcript · Draft").font(.headline).fixedSize()
                    Text("Live draft").font(.headline).fixedSize()
                    Text("Draft").font(.headline)
                }
                Spacer()
                Toggle("Follow", isOn: $follow).toggleStyle(.checkbox).fixedSize()
                CopyTranscript { live.transcript }.disabled(live.turns.isEmpty)
            }.padding(16)
            if let issue = live.issue {
                Text(issue).foregroundStyle(palette.quiet).padding(.horizontal, 16)
            }
            if interrupted || (live.turns.isEmpty && live.issue == nil) {
                Text(interrupted ? "Waiting for audio to resume…" : "Listening for speech…")
                    .foregroundStyle(palette.quiet).padding(.horizontal, 16)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(live.turns) { turn in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    VoiceMark(person: live.people[turn.voice])
                                    Spacer()
                                    Text(clockText(turn.start)).monospacedDigit().foregroundStyle(palette.quiet)
                                }
                                Text(turn.text).readingText().fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Color.clear.frame(height: 1).id("tail")
                    }.padding(.horizontal, 18)
                }
                .onChange(of: live.turns.last?.id, initial: true) {
                    if follow { proxy.scrollTo("tail", anchor: .bottom) }
                }
                .onChange(of: follow) { if follow { proxy.scrollTo("tail", anchor: .bottom) } }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
