import AppKit
import SwiftUI

@main struct RenderCheck {
    // Resolve the app's actual colors in the requested appearance, then composite
    // the translucent layers in display order before computing relative luminance.
    @MainActor static func checkContrast() throws -> String {
        var report = ["theme,scheme,increased,role,ratio,minimum"]
        for theme in ScribeTheme.allCases {
            for dark in [false, true] {
                for increased in [false, true] {
                    let name: NSAppearance.Name = increased
                        ? (dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
                        : (dark ? .darkAqua : .aqua)
                    let palette = Palette(theme: theme, dark: dark, highContrast: increased)
                    var env = EnvironmentValues()
                    env.colorScheme = dark ? .dark : .light
                    let appearance = NSAppearance(named: name)!
                    func over(_ color: Color, _ base: SIMD3<Double>) -> SIMD3<Double> {
                        var value = Color.Resolved(red: 0, green: 0, blue: 0)
                        appearance.performAsCurrentDrawingAppearance { value = color.resolve(in: env) }
                        let rgb = SIMD3(Double(value.red), Double(value.green), Double(value.blue))
                        return base + (rgb - base) * Double(value.opacity)
                    }
                    func luminance(_ rgb: SIMD3<Double>) -> Double {
                        func linear(_ x: Double) -> Double {
                            x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
                        }
                        return linear(rgb.x)*0.2126 + linear(rgb.y)*0.7152 + linear(rgb.z)*0.0722
                    }
                    func check(_ role: String, _ color: Color, _ surface: SIMD3<Double>, _ floor: Double = 4.5) throws {
                        let a = luminance(over(color, surface)), b = luminance(surface)
                        let ratio = (max(a,b) + 0.05) / (min(a,b) + 0.05)
                        let line = "\(theme.rawValue),\(dark ? "dark" : "light"),\(increased),\(role),\(ratio),\(floor)"
                        guard ratio >= floor else { throw Problem("Contrast below threshold: " + line) }
                        report.append(line)
                    }
                    let paper = over(palette.paper, .zero)
                    let panel = over(palette.panel, paper)
                    let active = over(palette.activeFill, paper)
                    try check("transcript", palette.ink, paper)
                    try check("active text", palette.ink, active)
                    try check("search match", palette.ink, over(palette.searchFill, paper))
                    try check("active search match", palette.ink, over(palette.searchFill, active))
                    try check("timecode", palette.quiet, active)
                    try check("metadata", palette.quiet, paper)
                    try check("panel text", palette.quiet, panel)
                    try check("sidebar selection", palette.ink, over(Color(nsColor: .unemphasizedSelectedContentBackgroundColor), panel))
                    try check("warning panel", palette.status(.systemOrange), panel, 3)
                    try check("follow", palette.accent, panel)
                    try check("action", palette.accent, paper)
                    try check("recording", palette.status(.systemRed), paper)
                    try check("ready", palette.status(.systemGreen), panel)
                    try check("warning", palette.status(.systemOrange), paper)
                    for i in 0...2 {
                        try check("badge \(i)", palette.voice(i), over(palette.badgeFill, active))
                    }
                    try check("playback", palette.accent, panel, 3)
                    try check("unplayed", palette.waveRemainder, panel, 3)
                    try check("indicator", palette.accent, active, 3)
                }
            }
        }
        return report.joined(separator: "\n") + "\n"
    }

    /// Checks which mark each state shows, then draws all of them at real size and enlarged.
    @MainActor static func checkMenuBarMark(_ studio: Studio, output: URL) throws {
        func expect(_ mark: MenuBarMark, _ state: String, still: Bool = false) {
            let shown = MenuBarMark(studio, still: still)
            precondition(shown == mark, "\(state) shows \(shown)")
        }
        let saved = (studio.recording, studio.signal, studio.meter, studio.live, studio.work, studio.progress)
        defer { (studio.recording, studio.signal, studio.meter, studio.live, studio.work, studio.progress) = saved }
        (studio.recording, studio.work, studio.progress) = (false, "", nil)
        expect(.idle, "ready")
        studio.work = "Reading audio"
        expect(.working(written: 0), "unknown total")
        studio.progress = 0.5
        expect(.working(written: 1.5), "half done")
        studio.progress = 1
        expect(.working(written: 3), "all done")
        (studio.work, studio.progress, studio.recording) = ("", nil, true)
        studio.signal = RecordingStatus(mic: .active, mac: .quiet)
        (studio.meter, studio.live) = ([], LiveTranscript())
        expect(.recording(loudness: 0, passages: 0), "silence")
        studio.meter = [1, 0, 0, 0]
        expect(.recording(loudness: 0, passages: 0), "sound that ended")
        studio.meter = [0, 0.03, 0]
        studio.live.turns = [Turn(start: 0, end: 1, voice: 0, text: "One")]
        expect(.recording(loudness: 2, passages: 1), "quiet speech")
        studio.meter = [1]
        studio.live.turns = Array(repeating: studio.live.turns[0], count: 9)
        expect(.recording(loudness: 4, passages: 3), "loud speech")
        expect(.recording(loudness: 3, passages: 3), "Reduce Motion, loud", still: true)
        studio.meter = [0]
        expect(.recording(loudness: 3, passages: 3), "Reduce Motion, silent", still: true)
        studio.signal = RecordingStatus(mic: .active, mac: .missing)
        expect(.interrupted, "Mac audio lost")
        studio.signal = RecordingStatus(mic: .missing, mac: .off)
        expect(.interrupted, "microphone lost")

        let marks: [(String, MenuBarMark)] = [
            ("Ready", .idle), ("Working, unknown", .working(written: 0)), ("Working, 42%", .working(written: 1.25)),
            ("Working, 83%", .working(written: 2.5)), ("Recording, silent", .recording(loudness: 0, passages: 0)),
            ("Recording, quiet", .recording(loudness: 1, passages: 1)), ("Recording, speech", .recording(loudness: 3, passages: 2)),
            ("Recording, loud", .recording(loudness: 4, passages: 3)), ("Interrupted", .interrupted)
        ]
        let pixels = marks.map { $0.1.image.tiffRepresentation! }
        precondition(Set(pixels).count == marks.count, "Two menu bar states look the same")
        precondition(marks.allSatisfy { $0.1.image.isTemplate && $0.1.image.size == MenuBarMark.size })
        precondition(MenuBarMark.idle.image === MenuBarMark.idle.image)

        let sheet = NSImage(size: NSSize(width: 1000, height: CGFloat(marks.count) * 100))
        sheet.lockFocus()
        for (column, ink) in [NSColor.black, .white].enumerated() {
            (column == 0 ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.16, alpha: 1)).setFill()
            NSRect(x: column * 500, y: 0, width: 500, height: Int(sheet.size.height)).fill()
            for (row, (name, mark)) in marks.enumerated() {
                let x = CGFloat(column * 500), y = sheet.size.height - CGFloat(row + 1) * 100
                let tinted = NSImage(size: MenuBarMark.size, flipped: false) { rect in
                    mark.image.draw(in: rect)
                    ink.set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: NSRect(x: x + 24, y: y + 42, width: 22, height: 16))
                tinted.draw(in: NSRect(x: x + 80, y: y + 10, width: 110, height: 80))
                (name as NSString).draw(at: CGPoint(x: x + 220, y: y + 40),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: ink])
            }
        }
        sheet.unlockFocus()
        try NSBitmapImageRep(data: sheet.tiffRepresentation!)!.representation(using: .png, properties: [:])!
            .write(to: output.appending(path: "menu-bar.png"))
        print("MENU BAR MARK PASSED · \(marks.count) distinct states on one canvas")
    }

    /// Checks which apps count as meetings and when the offer appears.
    static func checkMeetingOffers() {
        let names: [(String, String?, String?)] = [
            ("us.zoom.xos", nil, "Zoom"), ("com.microsoft.teams2.helper", nil, "Microsoft Teams"),
            ("com.google.Chrome.helper", nil, "Google Chrome"), ("com.apple.WebKit.GPU", "Safari Graphics and Media", "Safari"),
            ("com.apple.WebKit.GPU", "Mail Graphics and Media", nil), ("com.apple.WebKit.GPU", nil, nil),
            ("com.google.ChromeRemoteDesktop", nil, nil), ("com.apple.CoreSpeech", nil, nil), ("app.open-scribe.studio", nil, nil)
        ]
        for (bundle, process, name) in names {
            precondition(MeetingApps.name(bundle, process: process) == name, "\(bundle) \(process ?? "")")
        }
        var offers = MeetingOffers()
        func expect(_ offer: String?, _ apps: Set<String>, at now: Double, recording: Bool = false, ready: Bool = true) {
            let made = offers.update(apps, at: now, recording: recording, ready: ready)
            precondition(made == offer, "At \(now) offered \(made ?? "nothing")")
        }
        expect(nil, ["Zoom"], at: 0)
        expect(nil, [], at: 2)
        expect(nil, ["Zoom"], at: 40)
        expect(nil, ["Zoom"], at: 42)
        expect(nil, ["Zoom"], at: 44, ready: false)
        expect("Zoom", ["Zoom"], at: 46)
        expect(nil, ["Zoom", "Slack"], at: 48)
        expect("Slack", ["Zoom", "Slack"], at: 52)
        // A brief drop belongs to the same meeting. A longer one starts another.
        expect(nil, [], at: 60)
        expect(nil, ["Zoom"], at: 80)
        expect(nil, ["Zoom"], at: 100)
        expect(nil, [], at: 131)
        expect(nil, ["Zoom"], at: 140)
        expect("Zoom", ["Zoom"], at: 144)
        // A meeting that is already being recorded is never offered.
        expect(nil, ["Safari"], at: 200, recording: true)
        expect(nil, ["Safari"], at: 210)
        offers = MeetingOffers()
        expect(nil, ["Safari", "Zoom"], at: 0)
        expect("Safari", ["Safari", "Zoom"], at: 4)
        expect(nil, ["Safari", "Zoom"], at: 8)
        _ = MeetingApps.usingMicrophone()
        print("MEETING OFFERS PASSED · app names, one offer per meeting, waits, drops and active recordings")
    }

    @MainActor static func renderPrompts(_ studio: Studio, output: URL) throws {
        func draw(_ name: String, dark: Bool, _ view: some View) throws {
            let look = NSAppearance(named: dark ? .darkAqua : .aqua)!
            let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.palette, Palette(theme: .plum, dark: dark, highContrast: false)))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: true)
            window.appearance = look
            window.isReleasedWhenClosed = false
            window.contentView = host
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Problem("No bitmap") }
            look.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: rep) }
            precondition(!window.isVisible)
            try rep.representation(using: .png, properties: [:])!.write(to: output.appending(path: name + ".png"))
            window.contentView = nil
        }
        let saved = (studio.recording, studio.starting, studio.issue)
        defer { (studio.recording, studio.starting, studio.issue) = saved }
        (studio.recording, studio.starting, studio.issue) = (false, false, nil)
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            func prompt(_ asked: Bool = false) -> MeetingPrompt {
                MeetingPrompt(studio: studio, app: "Google Chrome", start: {}, close: {}, asked: asked)
            }
            try draw("prompt-\(mode)", dark: dark, prompt())
            studio.starting = true
            try draw("prompt-starting-\(mode)", dark: dark, prompt(true))
            studio.starting = false
            studio.issue = "Allow microphone access in System Settings → Privacy & Security, then try again."
            try draw("prompt-failed-\(mode)", dark: dark, prompt(true))
            studio.issue = nil
            try draw("settings-\(mode)", dark: dark, EditSheet(studio: studio, item: .settings))
        }
    }

    @MainActor static func main() throws {
        let initial = NSWorkspace.shared.frontmostApplication?.processIdentifier
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        try checkContrast().write(to: output.appending(path: "contrast.csv"), atomically: true, encoding: .utf8)
        let library = Library(root: output.appending(path: "PreviewLibrary"))
        let studio = Studio(library: library)
        studio.language = "en-US"
        studio.languages = ["en-US"]
        studio.installed = ["en-US"]
        let suite = "OpenScribe.Render." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var theme = ScribeTheme.plum
        var appearance = ColorScheme.light
        func render(_ name: String, _ width: CGFloat = 1160, _ height: CGFloat = 760) throws {
            let frame = NSRect(x: 0, y: 0, width: width, height: height)
            defaults.set(theme.rawValue, forKey: "scribeTheme")
            NSApp.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
            let view = Workspace(studio: studio).defaultAppStorage(defaults)
                .environment(\.colorScheme, appearance)
            let host = NSHostingController(rootView: view)
            let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: true)
            window.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
            window.toolbar = NSToolbar()
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.contentViewController = host
            window.setFrame(frame, display: false)
            let hosted = host.view
            hosted.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.18))
            hosted.layoutSubtreeIfNeeded()
            let content = hosted.superview ?? hosted
            content.wantsLayer = true
            content.layoutSubtreeIfNeeded()
            var rows: [NSTableRowView] = []
            func populate(_ view: NSView) {
                if let field = view as? NSSearchField {
                    precondition(hosted.bounds.contains(field.convert(field.bounds, to: hosted)),
                                 "Search field outside the window in \(name)")
                }
                if let table = view as? NSTableView {
                    for i in 0..<table.numberOfRows {
                        guard let row = table.rowView(atRow: i, makeIfNecessary: true) else { continue }
                        row.layoutSubtreeIfNeeded()
                        row.displayIfNeeded()
                        rows.append(row)
                    }
                }
                view.subviews.forEach(populate)
            }
            populate(content)
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { throw Problem("No bitmap") }
            window.appearance?.performAsCurrentDrawingAppearance {
                content.cacheDisplay(in: content.bounds, to: rep)
                if let graphics = NSGraphicsContext(bitmapImageRep: rep) {
                    let ctx = graphics.cgContext
                    // Offscreen AppKit omits the list's independently composited row layers.
                    for row in rows {
                        // A hidden window has no backdrop for the system selection material.
                        if row.isSelected {
                            ctx.setFillColor(NSColor.unemphasizedSelectedContentBackgroundColor.cgColor)
                            let rect = row.convert(row.bounds, to: nil).insetBy(dx: 10, dy: 0)
                            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil))
                            ctx.fillPath()
                        }
                        let item = row.view(atColumn: 0) as? NSView ?? row
                        if let cell = item.bitmapImageRepForCachingDisplay(in: item.bounds) {
                            item.cacheDisplay(in: item.bounds, to: cell)
                            if let image = cell.cgImage {
                                ctx.draw(image, in: item.convert(item.bounds, to: nil))
                            }
                        }
                    }
                    ctx.setBlendMode(.destinationOver)
                    ctx.setFillColor(NSColor.windowBackgroundColor.cgColor)
                    ctx.fill(content.bounds)
                }
            }
            precondition(!window.isVisible)
            try rep.representation(using: .png, properties: [:])!.write(to: output.appending(path: name + ".png"))
            window.contentView = nil
        }
        try render("start")
        try render("compact", 920, 640)
        studio.pinnedInput = studio.microphones.builtIn
        try render("pinned", 920, 640)
        studio.pinnedInput = nil
        appearance = .dark
        studio.source = .both
        studio.people = 3
        try render("mac-audio-dark", 920, 640)
        studio.source = .microphone
        studio.people = 0
        try render("start-dark", 920, 640)
        studio.issue = "The selected recording could not be opened. Choose another file."
        try render("error-dark", 920, 640)
        studio.issue = nil
        appearance = .light
        var meeting = Meeting(title: "Studio planning", source: "original.m4a", language: "en-US")
        meeting.duration = 134
        meeting.levels = (0..<420).map { i in Float(abs(sin(Double(i) * 0.17) * cos(Double(i)*0.74))) }
        meeting.turns = [
            Turn(start: 0, end: 9, voice: 0, text: "Can we walk through the installation before the print proofs arrive on Thursday? I want to leave time for changes."),
            Turn(start: 10, end: 18, voice: 1, text: "Yes. The gallery is free after lunch. I’ll bring the paper samples and the first set of labels."),
            Turn(start: 20, end: 32, voice: 2, text: "I’ll take a look at the lighting. The smaller pieces need a softer light, especially near the windows."),
            Turn(start: 37, end: 48, voice: 0, text: "Great. Let’s meet at two by the front desk. We can start with the west wall and go from there."),
            Turn(start: 49, end: 62, voice: 1, text: "I’ll add that to the calendar. Should I invite the rest of the team?"),
            Turn(start: 63, end: 68, voice: 2, text: "Yes, the installers will need the final measurements.")
        ]
        meeting.names = [0:"Ada", 1:"Robin", 2:"Jules"]
        studio.meetings = [meeting, Meeting(title: "Editorial check-in", source: "microphone.caf", language: "en-US", duration: 320),
                           Meeting(title: "Sample · Exhibition logistics", source: "microphone.caf", language: "en-US", duration: 950)]
        studio.selectedID = meeting.id
        studio.playhead = 22
        func checkEditor(_ item: Editor, label: String? = nil) throws {
            let sheet = EditSheet(studio: studio, item: item)
                .defaultAppStorage(defaults).environment(\.colorScheme, appearance)
            let host = NSHostingController(rootView: sheet)
            let window = NSWindow(contentViewController: host)
            window.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
            host.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            func inspect(_ view: NSView) -> Bool {
                if let node = view as? NSTextView {
                    return node.accessibilityRole() == .textArea && node.accessibilityLabel() == label && node.isEditable
                }
                return view.subviews.contains { inspect($0) }
            }
            if let label {
                precondition(inspect(host.view), "Missing editable text area: \(label)")
                print("Verified AXTextArea", appearance, label)
            } else {
                let view = host.view
                let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: rep)
                let mode = appearance == .dark ? "dark" : "light"
                try rep.representation(using: .png, properties: [:])!.write(to: output.appending(path: "mic-\(mode).png"))
            }
            precondition(!window.isVisible)
            window.contentView = nil
        }
        studio.meetings[0].names[0] = nil
        studio.meetings[0].turns[0].text = "Hi, I’m Ada. " + meeting.turns[0].text
        precondition(studio.suggestions[0] == "Ada")
        try render("suggestion")
        studio.meetings[0] = meeting
        try render("reader")
        try render("reader-compact", 920, 640)
        // Show the same generated topic in the sidebar and the editable reader.
        let topics = [(TitleChecks.checkout, "en-US", "checkout"), (TitleChecks.migration, "en-US", "migration"),
                      (TitleChecks.spanish, "es-ES", "marketing"), (TitleChecks.quality, "en-US", "quality")]
        for (text, language, term) in topics {
            let excerpt = [Turn(start: 0, end: 12, voice: 0, text: text)]
            let topic = MeetingTitle.extract(excerpt, language: language)
            print("Reader title", term, topic ?? "(keep original)")
            studio.meetings[0].turns = excerpt
            studio.meetings[0].names = [:]
            studio.meetings[0].title = topic ?? "Meeting"
            studio.search = term
            try render("automatic-title-" + term, 920, 640)
        }
        studio.search = ""
        studio.meetings[0] = meeting
        let gap = AudioGap(mac: false, start: 12, end: 22, storage: false)
        studio.meetings[0].gaps = [gap]
        studio.meetings[0].warning = gap.description
        try render("saved-gap", 920, 640)
        studio.meetings[0].turns = []
        studio.meetings[0].recovered = true
        studio.meetings[0].levels = []
        studio.meetings[0].warning = "Recovered after an interruption. Only Mac audio was readable."
        studio.meetings[0].gaps = [AudioGap(mac: false, start: 0, end: nil, storage: false)]
        try render("recovered", 920, 640)
        studio.meetings[0] = meeting
        for scheme in [ColorScheme.light, .dark] {
            appearance = scheme
            let mode = scheme == .dark ? "dark" : "light"
            try checkEditor(.personalNotes, label: "Personal meeting notes")
            try checkEditor(.line(meeting.turns[1]), label: "Transcript text at 00:10")
            studio.meetings[0].microphoneReport = MicrophoneReport(voiceWindows: 500, clearWindows: 450,
                quietWindows: 32, clippedFrames: 100, missingFrames: 0, coveredFrames: 2400, switches: 2,
                verified: 1, reversals: 1, bluetoothFrames: 720000)
            try checkEditor(.microphone)
            studio.meetings[0] = meeting
            studio.meetings[0].names[1] = "Alexandra Rodríguez-Winterbottom"
            studio.meetings[0].title = "Exhibition planning and accessibility review for the winter photography installation"
            studio.speakerFilter = 1
            studio.meetings[0].duration = 3912
            studio.speed = 1.25
            try render("stress-\(mode)", 920, 640)
            try render("wide-\(mode)", 1480, 900)
            studio.speakerFilter = nil
            studio.meetings[0] = meeting
            studio.find = "the"
            studio.speed = 1.25
            try render("find-\(mode)", 920, 640)
            studio.find = "missing words"
            studio.speakerFilter = 1
            try render("empty-\(mode)", 920, 640)
            studio.find = ""
            studio.speakerFilter = nil
            studio.speed = 1
            studio.notesPage = true
            studio.meetings[0].personalNotes = "Meet at the front desk at two. Start with the west wall."
            try render("personal-\(mode)")
            studio.notesPage = false
            studio.meetings[0].turns = []
            try render("audio-\(mode)", 920, 640)
            studio.meetings[0].duration = 10800
            studio.canCancel = true
            studio.work = "Transcribing · 42:10 of 3:00:00"
            studio.progress = 0.22
            try render("progress-\(mode)", 920, 640)
            studio.work = "Reading audio · 42:10"
            studio.progress = nil
            try render("progress-unknown-\(mode)", 920, 640)
            studio.work = ""
            studio.canCancel = false
            studio.meetings[0] = meeting
            studio.notice = "Transcription cancelled. The recording and earlier transcript are unchanged."
            try render("cancelled-\(mode)", 920, 640)
            studio.meetings[0].turns = []
            studio.notice = "Transcription cancelled. The recording is saved, without a transcript."
            try render("cancelled-audio-\(mode)", 920, 640)
            studio.meetings[0] = meeting
            studio.notice = nil
        }
        for choice in ScribeTheme.allCases {
            theme = choice
            for scheme in [ColorScheme.light, .dark] {
                appearance = scheme
                try render("\(choice.rawValue)-\(scheme == .dark ? "dark" : "light")", 920, 640)
            }
        }
        theme = .ocean
        appearance = .dark
        try render("wide", 1480, 900)
        let saved = studio.meetings[0]
        studio.meetings[0].names[1] = "Alexandra Rodríguez-Winterbottom"
        studio.meetings[0].title = "Exhibition planning and accessibility review for the winter photography installation"
        try render("long", 920, 640)
        studio.meetings[0] = saved
        studio.notesPage = true
        studio.meetings[0].personalNotes = "## My checklist\n\n- Bring **paper samples**\n- Review *lighting* near the windows"
        studio.meetings[0].notes = "# Exhibition plan\n\nThe team agreed on **Thursday**.\n\n1. Check the west wall\n2. Confirm the labels\n\n> Leave time for changes.\n\n```text\nGallery opens at two\n```"
        try render("notes")
        studio.meetings[0] = saved
        studio.source = .automatic
        studio.signal = RecordingStatus(mic: .active, mac: .quiet, device: "USB Microphone")
        studio.live = LiveTranscript(people: [
            .init(id: 0, words: 104, seconds: 44, confidence: 91, name: "Morgan"),
            .init(id: 1, words: 64, seconds: 28, confidence: 86),
            .init(id: 2, words: 13, seconds: 5)
        ], turns: meeting.turns.prefix(3).enumerated().map { i, turn in
            Turn(start: 54 + Double(i * 10), end: 63 + Double(i * 10), voice: i, text: turn.text)
        })
        let boardForCopy = NSPasteboard.withUniqueName()
        defer { boardForCopy.releaseGlobally() }
        studio.find = "Thursday"
        studio.speakerFilter = 0
        precondition(CopyTranscript.write(meeting.transcript, to: boardForCopy))
        precondition(boardForCopy.string(forType: .string)?.contains("[00:10] Robin: Yes.") == true)
        precondition(!CopyTranscript.write("", to: boardForCopy))
        precondition(boardForCopy.string(forType: .string) == meeting.transcript)
        studio.find = ""
        studio.speakerFilter = nil
        precondition(CopyTranscript.write(studio.live.transcript, to: boardForCopy))
        let draft = boardForCopy.string(forType: .string)!
        precondition(draft.hasPrefix("[00:54] Morgan?: ") && draft.contains("\n\n[01:04] Speaker 2: "))
        print("COPY ALL PASSED · saved and live transcripts on a private pasteboard")
        studio.recording = true
        studio.elapsed = 82
        studio.meter = Array(meeting.levels.prefix(100))
        try render("recording")
        studio.signal = RecordingStatus(mic: .missing, mac: .active)
        try render("reconnecting", 920, 640)
        studio.signal = RecordingStatus(mic: .missing, mac: .missing)
        try render("no-audio", 920, 640)
        studio.signal = RecordingStatus(mic: .recovered, mac: .active)
        try render("resumed", 920, 640)
        studio.signal = RecordingStatus(mic: .waiting, mac: .unavailable)
        try render("recording-compact", 920, 640)
        try checkMenuBarMark(studio, output: output)
        checkMeetingOffers()
        try renderPrompts(studio, output: output)
        let board = NSImage(size: NSSize(width: 1000, height: 5 * 380 + 20))
        board.lockFocus()
        NSColor(white: 0.93, alpha: 1).setFill()
        NSRect(origin: .zero, size: board.size).fill()
        for (i, choice) in ScribeTheme.allCases.enumerated() {
            let y = CGFloat(4 - i) * 380 + 20
            (choice.rawValue as NSString).draw(at: CGPoint(x: 24, y: y + 326),
                withAttributes: [.font: NSFont.systemFont(ofSize: 21, weight: .semibold),
                                 .foregroundColor: NSColor.black])
            for (column, mode) in ["light","dark"].enumerated() {
                let file = output.appending(path: "\(choice.rawValue)-\(mode).png")
                guard let shot = NSImage(contentsOf: file) else { throw Problem("Missing render") }
                shot.draw(in: NSRect(x: 24 + column * 492, y: Int(y), width: 460, height: 320))
            }
        }
        board.unlockFocus()
        let bitmap = NSBitmapImageRep(data: board.tiffRepresentation!)!
        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appending(path: "themes.png"))
        print("Invisible windows only. Frontmost application unchanged:", initial == NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }
}
