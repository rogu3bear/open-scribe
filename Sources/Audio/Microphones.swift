import AVFoundation
import CoreAudio

// Choose a device only for this session. Never change the system input or output.
struct Microphones: Equatable, Sendable {
    struct Input: Hashable, Sendable {
        let id, name: String
        let transport: UInt32
        var hardware: AudioDeviceID = 0
        var bluetooth: Bool {
            transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        }
        var local: Bool {
            guard transport == kAudioDeviceTransportTypeBuiltIn || transport == kAudioDeviceTransportTypeUSB else { return false }
            let label = (name + " " + id).lowercased()
            return !["loopback", "loop back", "aggregate", "blackhole", "virtual", "continuity", "iphone", "ipad",
                     "airplay", "remote", "multi-output", "soundflower"].contains { label.contains($0) }
        }

        // Read-only HAL queries. A process mute or a device mute must not
        // turn a quiet primary into an excuse to listen to another input.
        var muted: Bool {
            func flag(_ object: AudioObjectID, _ property: AudioObjectPropertySelector,
                      _ scope: AudioObjectPropertyScope, channel: UInt32 = 0) -> Bool {
                var address = AudioObjectPropertyAddress(mSelector: property, mScope: scope, mElement: channel)
                var size: UInt32 = 4, value: UInt32 = 0
                return AudioObjectHasProperty(object, &address)
                    && AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr && value != 0
            }
            guard hardware != 0 else { return false }
            return flag(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessInputMute, kAudioObjectPropertyScopeGlobal)
                || flag(hardware, kAudioDevicePropertyProcessMute, kAudioObjectPropertyScopeGlobal)
                || flag(hardware, kAudioDevicePropertyProcessMute, kAudioObjectPropertyScopeInput)
                || (0...2).contains { flag(hardware, kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput, channel: $0) }
        }
    }
    let system: Input?
    let builtIn: Input?
    var attached: [Input] = []

    var eligible: [Input] {
        var ids = Set<String>()
        // A Bluetooth output or a nearby headset alone is not an input choice.
        let devices = [system, builtIn].compactMap { $0 } + attached
        return devices.filter { ($0.local || ($0.bluetooth && $0 == system)) && ids.insert($0.id).inserted }
    }

    static func current() -> Microphones {
        func input(_ device: AVCaptureDevice) -> Input? {
            guard device.isConnected, !device.isSuspended, !device.isContinuityCamera else { return nil }
            var key = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
            var uid: CFString = device.uniqueID as CFString
            var size: UInt32 = 4, id: AudioDeviceID = 0
            let status = withUnsafePointer(to: &uid) {
                AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &key,
                                           UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
            }
            var transport: UInt32 = 0
            key.mSelector = kAudioDevicePropertyTransportType
            guard status == noErr, id != 0,
                  AudioObjectGetPropertyData(id, &key, 0, nil, &size, &transport) == noErr,
                  transport == UInt32(bitPattern: device.transportType) else { return nil }
            return Input(id: device.uniqueID, name: device.localizedName, transport: transport, hardware: id)
        }
        let system = AVCaptureDevice.default(for: .audio).flatMap(input)
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
        let attached = devices.devices.compactMap(input).filter { $0.local || $0.bluetooth }
        let builtIn = attached.first { $0.transport == kAudioDeviceTransportTypeBuiltIn }
        return Microphones(system: system, builtIn: builtIn, attached: attached)
    }
}

protocol MicrophoneSource: Sendable {
    func start(_ feed: MicrophoneFeed, input: Microphones.Input) async throws
    func stop() async
}

// Serialize blocking AVFoundation calls away from the UI and the file writers.
// A reopened session gets a new delegate but writes to the original Track.
actor Microphone: MicrophoneSource {
    private var session: AVCaptureSession?
    private var delegate: MicrophoneFeed?

    func start(_ feed: MicrophoneFeed, input route: Microphones.Input) throws {
        try Task.checkCancellation()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let device = AVCaptureDevice(uniqueID: route.id), device.isConnected, !device.isSuspended,
              !device.isContinuityCamera, route.transport == UInt32(bitPattern: device.transportType),
              route.local || route.bluetooth else {
            throw Problem("The selected microphone is unavailable. Check the input and microphone access.")
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(feed, queue: feed.queue)
        guard session.canAddInput(input) else { throw Problem("Cannot use the selected microphone.") }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw Problem("Cannot capture microphone audio.") }
        session.addOutput(output)
        try Task.checkCancellation()
        delegate = feed
        self.session = session
        session.startRunning()
        guard session.isRunning, !Task.isCancelled else {
            stop()
            throw Problem("The microphone did not start. Check the input device.")
        }
    }

    func stop() {
        session?.stopRunning()
        session = nil
        delegate = nil
    }
}

final class MicrophoneFeed: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue: DispatchQueue
    let bluetooth: Bool
    private let receive: @Sendable (MicrophoneFeed, CMSampleBuffer) -> Void

    init(queue: DispatchQueue, bluetooth: Bool, receive: @escaping @Sendable (MicrophoneFeed, CMSampleBuffer) -> Void) {
        self.queue = queue
        self.bluetooth = bluetooth
        self.receive = receive
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        write(sampleBuffer)
    }
    func write(_ sample: CMSampleBuffer) { receive(self, sample) }
}
