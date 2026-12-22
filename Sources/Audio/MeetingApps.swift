import AppKit
import CoreAudio

/// Finds meeting apps and browsers that are using the microphone. macOS shares
/// this without a permission. No audio, window title or web address is read.
enum MeetingApps {
    // Helpers add a suffix, as in com.google.Chrome.helper.
    private static let known = [
        "us.zoom": "Zoom", "com.microsoft.teams2": "Microsoft Teams", "com.microsoft.teams": "Microsoft Teams",
        "com.cisco.webexmeetingsapp": "Webex", "Cisco-Systems.Spark": "Webex", "com.tinyspeck.slackmacgap": "Slack",
        "com.hnc.Discord": "Discord", "com.apple.FaceTime": "FaceTime", "com.apple.avconferenced": "FaceTime",
        "com.google.Chrome": "Google Chrome", "com.apple.Safari": "Safari", "com.microsoft.edgemac": "Microsoft Edge",
        "org.mozilla.firefox": "Firefox", "com.brave.Browser": "Brave", "company.thebrowser.Browser": "Arc"
    ]

    /// `process` is the name macOS gives a shared WebKit helper, such as "Safari Graphics and Media".
    static func name(_ bundle: String, process: String? = nil) -> String? {
        if bundle == "com.apple.WebKit.GPU" { return process?.contains("Safari") == true ? "Safari" : nil }
        return known.first { bundle == $0.key || bundle.hasPrefix($0.key + ".") }?.value
    }

    static func usingMicrophone() -> Set<String> {
        var list = address(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr, size > 0 else { return [] }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &processes) == noErr else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        return Set(processes.prefix(count).compactMap { process in
            guard number(process, kAudioProcessPropertyIsRunningInput) == 1, let bundle = bundle(process) else { return nil }
            let owner = number(process, kAudioProcessPropertyPID).flatMap { NSRunningApplication(processIdentifier: pid_t(bitPattern: $0)) }
            return name(bundle, process: owner?.localizedName)
        })
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func number(_ process: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var property = address(selector), value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(process, &property, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func bundle(_ process: AudioObjectID) -> String? {
        var property = address(kAudioProcessPropertyBundleID), value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(process, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

/// Decides when to offer a recording: once per meeting, after the microphone has
/// been in use for a few seconds. A short drop doesn't count as a new meeting.
struct MeetingOffers {
    private struct Call { let since: Double; var seen: Double; var settled = false }
    private var calls: [String: Call] = [:]
    static let settle = 4.0, gap = 30.0

    /// `ready` is false while a recording can't start. The offer waits until it can.
    mutating func update(_ apps: Set<String>, at now: Double, recording: Bool, ready: Bool) -> String? {
        calls = calls.filter { now - $0.value.seen <= Self.gap }
        for app in apps {
            calls[app, default: Call(since: now, seen: now)].seen = now
            if recording { calls[app]?.settled = true }
        }
        guard ready, !recording else { return nil }
        let waiting = calls.filter { apps.contains($0.key) && !$0.value.settled && now - $0.value.since >= Self.settle }
        guard let next = waiting.min(by: { ($0.value.since, $0.key) < ($1.value.since, $1.key) })?.key else { return nil }
        // One answer covers every app in use, such as a browser beside Zoom.
        for app in apps { calls[app]?.settled = true }
        return next
    }
}
