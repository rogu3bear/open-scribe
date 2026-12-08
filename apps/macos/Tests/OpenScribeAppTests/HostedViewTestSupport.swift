import AppKit
import XCTest

@testable import OpenScribeApp

extension XCTestCase {
  @MainActor
  func assertEventually(
    file: StaticString = #filePath, line: UInt = #line, _ predicate: @MainActor () -> Bool
  ) async {
    let observed = await waitUntil(predicate)
    XCTAssertTrue(observed, file: file, line: line)
  }
}

@MainActor
extension NSView {
  /// Includes the receiver and visits subviews in AppKit order.
  func firstHostedView<View: NSView>(
    of type: View.Type, where matches: (View) -> Bool
  ) -> View? {
    if let view = self as? View, matches(view) { return view }
    for child in subviews {
      if let found = child.firstHostedView(of: type, where: matches) { return found }
    }
    return nil
  }

  func visitHostedViews(_ visit: (NSView) -> Void) {
    visit(self)
    for child in subviews { child.visitHostedViews(visit) }
  }

  var isVisibleHostedControl: Bool {
    !isHidden && !isHiddenOrHasHiddenAncestor && frame.width > 1 && frame.height > 1
  }

  func firstHostedAction(where matches: (NSButton) -> Bool) -> NSButton? {
    firstHostedView(of: NSButton.self) {
      !($0 is NSPopUpButton) && $0.isVisibleHostedControl && matches($0)
    }
  }

  func hostedActionButton(labeled label: String) -> NSButton? {
    firstHostedAction { $0.accessibilityLabel() == label }
  }

  func hostedLabeledField(labeled label: String) -> NSTextField? {
    firstHostedView(of: NSTextField.self) { $0.isVisibleHostedControl && $0.accessibilityLabel() == label }
  }

  func hostedResultButtons(matching matches: (String) -> Bool) -> [NSButton] {
    var buttons: [NSButton] = []
    visitHostedViews { view in
      guard let button = view as? NSButton, !(button is NSPopUpButton),
        button.isVisibleHostedControl
      else { return }
      if matches(button.title) || matches(button.accessibilityLabel() ?? "") {
        buttons.append(button)
      }
    }
    return buttons
  }

  var hostedTranscriptSearchField: NSSearchField? {
    firstHostedView(of: NSSearchField.self) { field in
      let label = "Search transcripts"
      return field.isVisibleHostedControl
        && (field.accessibilityLabel() == label || field.accessibilityIdentifier() == label
          || field.placeholderString == label)
    }
  }
}

@MainActor
func idleHostedContext() -> ContextScopeModel {
  ContextScopeModel(
    binding: { nil }, frames: IdleContextFrames(), permissionCheck: { .denied },
    permissionRequest: { .denied }, topology: { [] })
}

private struct IdleContextFrames: ContextFrameCapturing {
  func captureFrame(_ target: ContextCaptureTarget) async throws -> CGImage {
    throw CancellationError()
  }
}

@MainActor
func waitUntil(
  timeoutNanoseconds: UInt64 = 3_000_000_000, intervalNanoseconds: UInt64 = 10_000_000,
  _ predicate: @MainActor () -> Bool
) async -> Bool {
  let started = DispatchTime.now().uptimeNanoseconds
  while !predicate() {
    if DispatchTime.now().uptimeNanoseconds - started >= timeoutNanoseconds { return false }
    try? await Task.sleep(nanoseconds: intervalNanoseconds)
  }
  return true
}
