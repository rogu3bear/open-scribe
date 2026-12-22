import SwiftUI
import AppKit

/// Watches for meetings while Open Scribe runs and offers to record them.
@MainActor final class MeetingWatch {
    static let setting = "offerMeetingRecording"
    private static var enabled: Bool { UserDefaults.standard.object(forKey: setting) as? Bool ?? true }
    private let studio: Studio
    private let reader: @Sendable () -> Set<String>
    private var offers = MeetingOffers()
    private var panel: NSPanel?
    private var app = ""
    private var shown = 0.0
    private var asked = false

    init(studio: Studio, reader: @escaping @Sendable () -> Set<String> = MeetingApps.usingMicrophone) {
        self.studio = studio
        self.reader = reader
    }

    func run() async {
        while !Task.isCancelled {
            if Self.enabled {
                let apps = await Task.detached(priority: .utility) { [reader] in reader() }.value
                update(apps, at: ProcessInfo.processInfo.systemUptime)
            } else {
                offers = MeetingOffers()
                close()
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func update(_ apps: Set<String>, at now: Double) {
        // Leave a failed start on screen until it's read.
        let failed = asked && !studio.recording && studio.issue != nil
        if panel != nil, !studio.starting, !failed,
           studio.locked || !apps.contains(app) || now - shown > 30 { close() }
        let offer = offers.update(apps, at: now, recording: studio.recording || studio.starting,
                                  ready: !studio.locked && !studio.editing && panel == nil)
        if let offer { show(offer, at: now) }
    }

    private func show(_ app: String, at now: Double) {
        (self.app, shown, asked) = (app, now, false)
        let view = MeetingPrompt(studio: studio, app: app, start: { [weak self] in
            self?.asked = true
            self?.studio.start()
        }, close: { [weak self] in self?.close() })
        let host = ClickThroughHost(rootView: view)
        let panel = PromptPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.contentView = host
        panel.title = "Record this meeting?"
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        if let area = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - panel.frame.width - 14, y: area.maxY - 12))
        }
        self.panel = panel
        // Shown above the meeting without taking the keyboard away from it.
        panel.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 1 }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "Record this meeting? \(app) is using the microphone.",
            .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }

    private func close() {
        panel?.close()
        panel = nil
    }
}

private final class PromptPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// The first click works even though another app is in front.
private final class ClickThroughHost: NSHostingView<MeetingPrompt> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct MeetingPrompt: View {
    let studio: Studio
    let app: String
    let start: () -> Void
    let close: () -> Void
    @State var asked = false
    @AppStorage("scribeTheme") private var theme: ScribeTheme = .plum
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = Palette(theme: theme, dark: scheme == .dark, highContrast: contrast == .increased)
        let problem = asked && !studio.starting && !studio.recording ? studio.issue : nil
        HStack(alignment: .top, spacing: 14) {
            Image(nsImage: (problem == nil ? MenuBarMark.idle : .interrupted).image)
                .resizable().frame(width: 33, height: 24)
                .foregroundStyle(problem == nil ? palette.accent : palette.status(.systemOrange))
                .padding(.top, 3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(problem == nil ? "Record this meeting?" : "Recording didn’t start").font(.system(size: 14, weight: .semibold))
                Text(problem ?? "\(app) is using the microphone. Ask everyone before recording.")
                    .font(.callout).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer()
                    if problem != nil {
                        Button("Close", action: close)
                    } else if studio.starting {
                        ProgressView().controlSize(.small)
                        Text("Preparing audio…").foregroundStyle(palette.quiet)
                    } else {
                        Button("Not Now", action: close)
                        Button { asked = true; start() } label: {
                            // Dark mode accents are light, so white text would fade.
                            Text("Start Recording").foregroundStyle(scheme == .dark ? .black : .white)
                        }.buttonStyle(.borderedProminent)
                            .disabled(studio.locked || studio.editing)
                    }
                }.frame(height: 26).padding(.top, 8)
            }
        }
        .padding(16).frame(width: 350)
        .foregroundStyle(palette.ink).tint(palette.accent)
        // The prompt never takes focus, so its main button would look inactive.
        .environment(\.appearsActive, true)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(palette.ink.opacity(0.12)) }
        .onChange(of: studio.recording) { if studio.recording { close() } }
    }
}
