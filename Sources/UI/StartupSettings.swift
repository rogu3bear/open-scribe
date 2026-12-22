import SwiftUI
import ServiceManagement

/// Open at login and the meeting offer, which only works while the app runs.
struct StartupSettings: View {
    @Environment(\.palette) private var palette
    @AppStorage(MeetingWatch.setting) private var offers = true
    @State private var login = SMAppService.Status.notRegistered
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Open at login", isOn: Binding(get: { login == .enabled || login == .requiresApproval }, set: open))
            if login == .requiresApproval {
                Text("macOS needs your approval. Turn on Open Scribe in Login Items.").foregroundStyle(palette.quiet)
                Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
            }
            if let problem { Text(problem).foregroundStyle(palette.status(.systemOrange)) }
            Toggle("Offer to record when a meeting starts", isOn: $offers)
            Text("While it’s open, Open Scribe checks whether a meeting app or browser is using the microphone. It doesn’t listen until you start recording.")
                .foregroundStyle(palette.quiet)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { login = SMAppService.mainApp.status }
        // The person may change this in System Settings and come back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login = SMAppService.mainApp.status
        }
    }

    private func open(_ on: Bool) {
        problem = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            problem = "Couldn’t change this setting. " + error.localizedDescription
        }
        login = SMAppService.mainApp.status
        // macOS reports an error when approval is pending. The approval text covers it.
        if login == .requiresApproval { problem = nil }
    }
}
