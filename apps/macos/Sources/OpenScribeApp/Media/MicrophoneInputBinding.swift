import CoreAudio
import Foundation

/// The input selected for this recording. Identity is the Core Audio unique ID.
/// A later device with a different ID is not the selected microphone.
struct MicrophoneDeviceIdentity: Equatable, Sendable {
  var uniqueID: String
  var localizedName: String
}

enum MicrophoneDeviceProbe {
  /// Production input. Tests inject their own closure and do not call this.
  @MainActor static func currentInput() -> MicrophoneDeviceIdentity? {
    try? CoreAudioInputDevice.currentInput()
  }
}

/// Resolving a UID and selecting it are separate steps: the device can disappear
/// or its numeric ID can be reused in between. Read back the actual selected UID.
struct MicrophoneInputBinding: Sendable {
  let resolve: @Sendable (String) throws -> AudioDeviceID
  let select: @Sendable (AudioDeviceID) throws -> Void
  let selectedUID: @Sendable () throws -> String

  func bind(_ device: MicrophoneDeviceIdentity?) throws {
    guard let device, !device.uniqueID.isEmpty else {
      throw MicrophoneCaptureAdapterError.inputDeviceUnavailable
    }
    let id = try resolve(device.uniqueID)
    guard id != kAudioObjectUnknown else {
      throw MicrophoneCaptureAdapterError.inputDeviceUnavailable
    }
    try select(id)
    try validate(device)
  }

  func validate(_ device: MicrophoneDeviceIdentity) throws {
    guard try selectedUID() == device.uniqueID else {
      throw MicrophoneCaptureAdapterError.inputDeviceChanged
    }
  }
}

enum CoreAudioInputDevice {
  /// Reading the HAL inventory neither opens a device nor changes the Mac's input.
  static func availableInputs() -> [MicrophoneDeviceIdentity] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    let stride = MemoryLayout<AudioDeviceID>.stride
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
      size >= stride, Int(size).isMultiple(of: stride) else { return [] }
    var devices = [AudioDeviceID](repeating: 0, count: Int(size) / stride)
    let result = devices.withUnsafeMutableBufferPointer { buffer in
      AudioObjectGetPropertyData(system, &address, 0, nil, &size, buffer.baseAddress!)
    }
    guard result == noErr else { return [] }
    return devices.prefix(Int(size) / stride).compactMap { device in
      var streams = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain)
      var bytes: UInt32 = 0
      guard isAlive(device), AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &bytes) == noErr,
        bytes >= MemoryLayout<AudioStreamID>.stride else { return nil }
      return try? identity(of: device)
    }.sorted { $0.localizedName.localizedStandardCompare($1.localizedName) == .orderedAscending }
  }

  static func currentInput() throws -> MicrophoneDeviceIdentity {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var device = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
        &size, &device) == noErr, device != kAudioObjectUnknown
    else { throw MicrophoneCaptureAdapterError.inputDeviceUnavailable }
    guard isAlive(device) else { throw MicrophoneCaptureAdapterError.inputDeviceUnavailable }
    return try identity(of: device)
  }

  private static func isAlive(_ device: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var alive: UInt32 = 0
    var size = UInt32(MemoryLayout.size(ofValue: alive))
    return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive) == noErr && alive != 0
  }

  private static func identity(of device: AudioDeviceID) throws -> MicrophoneDeviceIdentity {
    MicrophoneDeviceIdentity(
      uniqueID: try uniqueID(device),
      localizedName: (try? stringValue(kAudioObjectPropertyName, device: device)) ?? "Microphone")
  }

  static func resolve(_ uid: String) throws -> AudioDeviceID {
    var qualifier = uid as CFString
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var device = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = withUnsafePointer(to: &qualifier) { pointer in
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size),
        pointer, &size, &device)
    }
    guard status == noErr, device != kAudioObjectUnknown else {
      throw MicrophoneCaptureAdapterError.inputDeviceUnavailable
    }
    return device
  }

  static func uniqueID(_ device: AudioDeviceID) throws -> String {
    try stringValue(kAudioDevicePropertyDeviceUID, device: device)
  }

  private static func stringValue(_ selector: AudioObjectPropertySelector, device: AudioDeviceID)
    throws -> String
  {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &value) { pointer in
      AudioObjectGetPropertyData(device, &address, 0, nil, &size, pointer)
    }
    guard status == noErr, let value else {
      throw MicrophoneCaptureAdapterError.inputDeviceUnavailable
    }
    // Both UID and object-name properties transfer a retained CFString.
    return value.takeRetainedValue() as String
  }
}

/// The next recording follows the Mac input unless the user chose a specific
/// device in Sources. A saved UID never authorizes a substitute with the same name.
@MainActor
final class RecordingMicrophoneInputs {
  static let preferenceKey = "OpenScribeRecordingMicrophone"
  private let defaults: UserDefaults
  private let inventory: () -> [MicrophoneDeviceIdentity]
  private let readDefault: () -> MicrophoneDeviceIdentity?
  private var observation: InputDeviceObservation?
  private(set) var available: [MicrophoneDeviceIdentity] = []
  private(set) var systemDefault: MicrophoneDeviceIdentity?
  private(set) var preferred: MicrophoneDeviceIdentity?
  var didChange: (() -> Void)?

  init(defaults: UserDefaults, inventory: @escaping () -> [MicrophoneDeviceIdentity],
    readDefault: @escaping () -> MicrophoneDeviceIdentity?
  ) {
    self.defaults = defaults
    self.inventory = inventory
    self.readDefault = readDefault
    if let saved = defaults.dictionary(forKey: Self.preferenceKey),
      let uid = saved["uid"] as? String, !uid.isEmpty, let name = saved["name"] as? String {
      preferred = MicrophoneDeviceIdentity(uniqueID: uid, localizedName: name)
    }
    refresh()
  }

  static func system(defaults: UserDefaults) -> RecordingMicrophoneInputs {
    let inputs = RecordingMicrophoneInputs(defaults: defaults, inventory: CoreAudioInputDevice.availableInputs,
      readDefault: MicrophoneDeviceProbe.currentInput)
    inputs.observation = InputDeviceObservation { [weak inputs] in inputs?.refresh() }
    return inputs
  }

  var next: MicrophoneDeviceIdentity? {
    guard let preferred else { return systemDefault }
    return available.first { $0.uniqueID == preferred.uniqueID }
  }

  var unavailableMessage: String? {
    guard next == nil else { return nil }
    if let preferred {
      return "Reconnect \(preferred.localizedName) or choose another microphone in Sources."
    }
    return "Connect a microphone or choose an available input in Sources."
  }

  func select(_ device: MicrophoneDeviceIdentity?) {
    if let device {
      guard available.contains(where: { $0.uniqueID == device.uniqueID }) else { return }
      defaults.set(["uid": device.uniqueID, "name": device.localizedName], forKey: Self.preferenceKey)
    } else {
      defaults.removeObject(forKey: Self.preferenceKey)
    }
    preferred = device
    didChange?()
  }

  func refresh() {
    let devices = inventory()
    let current = readDefault()
    guard devices != available || current != systemDefault else { return }
    available = devices
    systemDefault = current
    didChange?()
  }
}

private final class InputDeviceObservation {
  private let listener: AudioObjectPropertyListenerBlock
  private var addresses: [AudioObjectPropertyAddress] = []

  init(changed: @escaping @MainActor @Sendable () -> Void) {
    listener = { _, _ in Task { @MainActor in changed() } }
    for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
      var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
      if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
        &address, .main, listener) == noErr { addresses.append(address) }
    }
  }

  deinit {
    for var address in addresses {
      AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
        &address, .main, listener)
    }
  }
}
