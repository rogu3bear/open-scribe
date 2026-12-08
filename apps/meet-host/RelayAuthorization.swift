import AppKit
import Darwin
import Foundation
import Security

struct RelayConfiguration: Decodable {
  let appPath: String
  let appBundleID: String
  let appCDHash: String
  let libraryRoot: String

  var bundle: URL { URL(fileURLWithPath: appPath, isDirectory: true) }
  var meetDirectory: URL {
    URL(fileURLWithPath: libraryRoot, isDirectory: true).appendingPathComponent("meet", isDirectory: true)
  }

  func validate() throws {
    guard [appPath, libraryRoot].allSatisfy({ $0.hasPrefix("/") }),
      appBundleID == "app.open-scribe.dev" || appBundleID == "app.open-scribe.dev.verification",
      Bundle(url: bundle)?.bundleIdentifier == appBundleID,
      bundle.resolvingSymlinksInPath().path == appPath,
      meetDirectory.resolvingSymlinksInPath().path == meetDirectory.path,
      try RelayAuthorization.staticCDHash(at: bundle) == appCDHash
    else { throw RelayError.configuration }
  }
}

enum RelayAuthorization {
  static let origin = "chrome-extension://eabjncomhakkpmogfijpfgapagngpnae/"

  static func requireChrome(arguments: [String]) throws {
    guard Array(arguments.dropFirst()) == [origin] else { throw RelayError.caller }
    let parent = getppid()
    var code: SecCode?
    let attributes = [kSecGuestAttributePid as String: NSNumber(value: parent)] as CFDictionary
    var requirement: SecRequirement?
    let expression = "anchor apple generic and identifier \"com.google.Chrome\" and certificate leaf[subject.OU] = \"EQHXZ8M8AV\""
    guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
      SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
      let code, let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
      parent == getppid()
    else { throw RelayError.caller }
  }

  static func requireApp(peer descriptor: Int32, configuration: RelayConfiguration) throws {
    var uid = uid_t.max
    var gid = gid_t.max
    var token = audit_token_t()
    var size = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getpeereid(descriptor, &uid, &gid) == 0, uid == geteuid(),
      getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
      size == MemoryLayout<audit_token_t>.size
    else { throw RelayError.peer }
    let bytes = withUnsafeBytes(of: &token) { Data($0) }
    let attributes = [kSecGuestAttributeAudit as String: bytes] as CFDictionary
    var code: SecCode?
    var staticCode: SecStaticCode?
    var path: CFURL?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
      let code, SecCodeCheckValidity(code, [], nil) == errSecSuccess,
      SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
      SecCodeCopyPath(staticCode, [], &path) == errSecSuccess, let codePath = path as URL?,
      acceptedAppPath(codePath, configuration: configuration), try cdHash(staticCode) == configuration.appCDHash
    else { throw RelayError.peer }
  }

  static func staticCDHash(at bundle: URL) throws -> String {
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess,
      let code, SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess
    else { throw RelayError.configuration }
    return try cdHash(code)
  }

  private static func cdHash(_ code: SecStaticCode) throws -> String {
    var dictionary: CFDictionary?
    guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &dictionary) == errSecSuccess,
      let information = dictionary as? [String: Any], let digest = information[kSecCodeInfoUnique as String] as? Data
    else { throw RelayError.peer }
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  private static func acceptedAppPath(_ url: URL, configuration: RelayConfiguration) -> Bool {
    let canonical = url.resolvingSymlinksInPath().path
    return canonical == configuration.appPath || canonical == Bundle(url: configuration.bundle)?.executableURL?.path
  }
}
