import SwiftUI
import AppKit

@MainActor final class AppLife: NSObject, NSApplicationDelegate {
    let studio = Studio()

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        studio.requestQuit { sender.reply(toApplicationShouldTerminate: true) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            while !Task.isCancelled {
                studio.tick()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

private struct TranscriptCommands: Commands {
    @FocusedValue(\.findTranscript) private var find
    @FocusedValue(\.scribeEditor) private var editor
    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { editor?.wrappedValue = .settings }
                .keyboardShortcut(",").disabled(editor == nil)
        }
        CommandGroup(after: .pasteboard) {
            Button("Find in Transcript…") { find?.wrappedValue = true }
                .keyboardShortcut("f").disabled(find == nil)
        }
    }
}

@main struct OpenScribe: App {
    @AppStorage("scribeTheme") private var theme: ScribeTheme = .plum
    @NSApplicationDelegateAdaptor(AppLife.self) private var life

    var body: some Scene {
        Window("Open Scribe", id: "studio") {
            Workspace(studio: life.studio)
                .windowDismissBehavior(life.studio.recording || life.studio.starting ? .disabled : .automatic)
                .task { await life.studio.refreshLanguages() }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1160, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            SidebarCommands()
            TranscriptCommands()
            CommandGroup(replacing: .newItem) {
                Button("New Meeting") { life.studio.select(nil) }.keyboardShortcut("n")
                    .disabled(life.studio.locked)
                Button("Import Recording…") { life.studio.chooseFile() }.keyboardShortcut("o")
                    .disabled(life.studio.locked)
            }
            CommandGroup(after: .toolbar) {
                Picker("Color Theme", selection: $theme) {
                    ForEach(ScribeTheme.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(option)
                    }
                }.pickerStyle(.menu)
            }
            CommandMenu("Recording") {
                Button("Start Recording", action: life.studio.start)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(life.studio.locked || life.studio.editing)
                Button("Stop and Transcribe") { life.studio.stop() }
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                    .disabled(!life.studio.recording)
                Button("Play or Pause") { life.studio.playOrPause() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(life.studio.locked || life.studio.selected == nil)
            }
        }
        MenuBarExtra {
            RecordingMenu(studio: life.studio)
        } label: {
            let signal = life.studio.signal
            let alert = life.studio.recording && (signal.mic.lost || (signal.mac != .off && signal.mac.lost))
            Image(systemName: alert ? "exclamationmark.triangle.fill" : life.studio.recording ? "record.circle.fill" : "waveform")
                .accessibilityLabel(alert ? "Open Scribe audio interrupted" : life.studio.recording ? "Open Scribe recording" : "Open Scribe")
        }
    }
}

private struct RecordingMenu: View {
    @Bindable var studio: Studio
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        if studio.recording {
            Button("Stop and Transcribe · " + clockText(studio.elapsed)) { studio.stop() }
            if studio.signal.noAudio { Text("No audio coming in") }
            Text(studio.micLabel)
            if !studio.signal.macLabel.isEmpty { Text(studio.signal.macLabel) }
        } else if studio.locked {
            Text(studio.starting ? "Preparing audio…" : studio.work)
        } else {
            Button("Start Recording", action: studio.start).disabled(studio.editing)
            Picker("Audio source", selection: $studio.source) {
                ForEach(AudioSource.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.disabled(studio.editing)
            MicrophoneChoice(studio: studio).disabled(studio.editing)
            if let issue = studio.issue { Text(issue) }
        }
        Divider()
        Button("Show Open Scribe") {
            openWindow(id: "studio")
            NSApp.activate()
        }
        Button("Quit Open Scribe") { NSApp.terminate(nil) }.disabled(studio.starting)
    }
}
