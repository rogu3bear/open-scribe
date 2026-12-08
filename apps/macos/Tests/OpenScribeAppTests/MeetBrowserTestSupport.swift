import AppKit
import AVFoundation
import CryptoKit
import Darwin
import SwiftUI
import XCTest

@testable import OpenScribeApp

struct BrowserMeetTestFailure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

struct BrowserMeetTestBridge {
  let root: URL
  var socketPath: String { root.appendingPathComponent("bridge.sock").path }

  init(_ suppliedPath: String) throws {
    let path = URL(fileURLWithPath: suppliedPath).resolvingSymlinksInPath().path
    var info = stat()
    guard suppliedPath.hasPrefix("/"), path.hasPrefix("/tmp/") || path.hasPrefix("/private/tmp/"),
      lstat(path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
      info.st_mode & 0o077 == 0 else {
      throw BrowserMeetTestFailure("The browser bridge needs an owned private /tmp rendezvous directory.")
    }
    root = URL(fileURLWithPath: path, isDirectory: true)
  }

  func open() throws -> FileHandle {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var address = sockaddr_un()
    let bytes = socketPath.utf8CString
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
      throw BrowserMeetTestFailure("The test socket path exceeds macOS’s Unix socket limit.")
    }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard result == 0, chmod(socketPath, 0o600) == 0, Darwin.listen(fd, 1) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    return handle
  }

  func accept(clientFrom listener: Int32) async throws -> MeetTabConnection {
    try await Task.detached {
      var pending = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
      guard poll(&pending, 1, 40_000) > 0 else { throw BrowserMeetTestFailure("No disposable browser connected in 40 seconds.") }
      let client = Darwin.accept(listener, nil, nil)
      guard client >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
      var uid: uid_t = 0
      var gid: gid_t = 0
      guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
        Darwin.close(client)
        throw POSIXError(.EACCES)
      }
      _ = fcntl(client, F_SETFD, FD_CLOEXEC)
      return MeetTabConnection(fd: client)
    }.value
  }

  func publish(_ name: String, _ fields: [String: Any]) throws {
    let url = root.appendingPathComponent("\(name).json")
    guard !FileManager.default.fileExists(atPath: url.path) else {
      throw BrowserMeetTestFailure("The rendezvous directory already contains \(name).json.")
    }
    try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .prettyPrinted]).write(to: url, options: .atomic)
  }

  func cued(_ name: String) -> Bool {
    FileManager.default.fileExists(atPath: root.appendingPathComponent("\(name).cue").path)
  }

  func save(_ segment: NativeTimelineSegment, source: String) throws -> [String: Any] {
    let lease = try segment.media.lease()
    defer { withExtendedLifetime(lease) {} }
    let descriptor = lease.playbackDescriptor()
    guard descriptor.byteLength > 0, descriptor.byteLength <= 16_777_216 else {
      throw BrowserMeetTestFailure("Test segment does not fit the fixture’s bounded export.")
    }
    var pcm = Data(count: Int(descriptor.byteLength))
    let exact = pcm.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) -> Bool in
      var offset = 0
      while offset < target.count {
        let n = Darwin.pread(descriptor.fileDescriptor, target.baseAddress!.advanced(by: offset), target.count - offset, off_t(offset))
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { return false }
        offset += n
      }
      return true
    }
    let digest = SHA256.hash(data: pcm).map { String(format: "%02x", $0) }.joined()
    guard exact, digest == descriptor.digestSha256 else { throw BrowserMeetTestFailure("Saved CAF bytes did not match their Rust lease.") }
    let output = root.appendingPathComponent("\(source)-\(segment.sequence).caf")
    if fclonefileat(descriptor.fileDescriptor, AT_FDCWD, output.path, 0) != 0 {
      let cloneError = errno
      guard cloneError == ENOTSUP || cloneError == EXDEV || cloneError == ENOSYS else {
        throw POSIXError(POSIXErrorCode(rawValue: cloneError) ?? .EIO)
      }
      try pcm.write(to: output, options: [.withoutOverwriting])
    }
    return ["path": output.path, "sampleCount": segment.sampleCount, "channels": segment.channels,
      "sequence": segment.sequence, "startNanoseconds": segment.startNanoseconds, "sha256": digest]
  }
}

@MainActor
final class BrowserMeetWorkspace {
  let navigation = MainWorkspaceNavigation()
  let store: RuntimeLibraryStore
  let transcripts: TranscriptLibraryModel
  private let recovery: RecoveredSessionController
  private let recorder: LiveMicrophoneRecordingController
  private let speech: SpeechTranscriptionModel
  private let pressure: SystemPressureMonitor
  private let scheduler: TranscriptionScheduler
  private let imports: ImportedMediaAuthorityAdapter
  private let context: ContextScopeModel

  init(root: URL, recorder: LiveMicrophoneRecordingController, defaults: UserDefaults) async {
    self.recorder = recorder
    let recovery = RecoveredSessionController(managedRoot: root)
    self.recovery = recovery
    recorder.isLaunchRecoveryPending = { !recovery.captureSafetyComplete }
    let store = RuntimeLibraryStore(managedRoot: root, isLaunchRecoveryPending: { !recovery.captureSafetyComplete })
    self.store = store
    transcripts = TranscriptLibraryModel(managedRoot: root)
    imports = ImportedMediaAuthorityAdapter(canBeginImport: { recorder.canStart },
      importer: { title, file in try store.importManagedAudio(title: title, sourceURL: file) })
    let speech = SpeechTranscriptionModel(managedRoot: root)
    self.speech = speech
    let pressure = SystemPressureMonitor(libraryRoot: root, samplesAutomatically: false)
    self.pressure = pressure
    scheduler = TranscriptionScheduler(managedRoot: root, speech: speech, store: store,
      liveRecording: recorder, recovery: recovery, pressure: pressure, defaults: defaults)
    context = idleHostedContext()
    recovery.recoverOnLaunch()
    await recovery.waitForLaunchRecovery()
    store.refresh()
  }

  func mount(defaults: UserDefaults) -> NSWindow {
    let view = ContentView(store: store, importedMediaAuthority: imports, liveRecording: recorder,
      recoveredSessions: recovery, transcripts: transcripts, speech: speech, scheduler: scheduler,
      pressure: pressure, context: context, navigation: navigation)
    let host = NSHostingView(rootView: view.defaultAppStorage(defaults))
    host.sizingOptions = []
    let size = NSSize(width: 1040, height: 720)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.title = "Open Scribe Disposable Browser Sound Check"
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(size)
    window.orderFront(nil)
    window.displayIfNeeded()
    return window
  }
}
