import Combine
import SwiftUI
import UniformTypeIdentifiers

/// The main window: the library on the left; on the right, the recording in
/// progress as a live transcript, or a saved conversation as an interview.
struct ContentView: View {
  @Environment(\.isSceneVerification) private var isSceneVerification
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ObservedObject var store: RuntimeLibraryStore
  @ObservedObject var importedMediaAuthority: ImportedMediaAuthorityAdapter
  @ObservedObject var liveRecording: LiveMicrophoneRecordingController
  @ObservedObject var recoveredSessions: RecoveredSessionController
  @ObservedObject var transcripts: TranscriptLibraryModel
  @ObservedObject var speech: SpeechTranscriptionModel
  @ObservedObject var scheduler: TranscriptionScheduler
  @ObservedObject var pressure: SystemPressureMonitor
  @ObservedObject var context: ContextScopeModel
  @ObservedObject var navigation: MainWorkspaceNavigation
  /// Titles and name suggestions. Hosted proofs keep the inert default, so
  /// no language model runs inside them.
  @ObservedObject var suggestions: ConversationSuggestionModel = .inert
  /// Transcript export asks for a destination. The panel is the shipped
  /// default; a hosted proof can supply a file URL and still press Export.
  var exportTranscriptDestination: @MainActor (String) -> URL? = ConversationExportPanel.choose
  @StateObject private var librarySearch = LibrarySearchState()
  @State private var showsSources = false

  private var canChooseSources: Bool { liveRecording.canStart || liveRecording.canResume }

  private func setSourcesVisible(_ visible: Bool) {
    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
      showsSources = visible
    }
  }

  private var selectedSessionId: String? {
    navigation.selectedSessionId
  }

  private var selectedSession: RuntimeSessionPresentation? {
    store.library.session(selectedSessionId)
  }

  private var selectableCurrentSessionId: String? {
    store.currentSession.flatMap { $0.didNotRecord ? nil : $0.sessionId }
  }

  private var canRecord: Bool {
    MainWorkspaceActions.canRecord(
      liveCanStart: liveRecording.canStart, importIsBusy: importedMediaAuthority.isBusy)
  }

  private var recordingReady: Bool {
    canRecord && liveRecording.microphoneInputs?.unavailableMessage == nil
  }

  private var actions: ConversationActions {
    ConversationActions(
      store: store, transcripts: transcripts, playback: recoveredSessions,
      recorderIdle: liveRecording.canStart)
  }

  private var workspaceSplit: some View {
    NavigationSplitView {
      LibrarySidebar(
        store: store, transcripts: transcripts, speech: speech,
        scheduler: scheduler, pressure: pressure, navigation: navigation,
        search: librarySearch, actions: actions, canImportAudio: canImport,
        onImportAudio: { importedMediaAuthority.chooseAndImport() }, onOpenSearchHit: openSearchHit
      )
    } detail: {
      detail
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
          if showsSources {
            RecorderSourcesControl(
              recorder: liveRecording, store: store,
              presentation: .panel(onClose: { setSourcesVisible(false) }))
              .transition(reduceMotion ? .identity : .move(edge: .trailing))
          }
        }
        .clipped()
    }
    .navigationSplitViewStyle(.balanced)
  }

  var body: some View {
    GeometryReader { viewport in
      workspaceSplit.frame(width: viewport.size.width, height: viewport.size.height)
    }
    .background {
      AudioDropMount { urls in
        importedMediaAuthority.stageDroppedAudio(urls)
      }
    }
    .overlay(alignment: .top) {
      if importedMediaAuthority.pendingAudioImport != nil {
        DropConfirmationMount(authority: importedMediaAuthority)
          .frame(maxWidth: 760)
          .padding(.horizontal, 16)
      }
    }
    .overlay(alignment: .bottom) {
      if let output = transcripts.backgroundOutput {
        InterviewNotice(
          message: output.message, isProblem: output.isFailure,
          actions: [("Dismiss", transcripts.dismissBackgroundOutput)]
        )
        .padding(12)
        .background(.regularMaterial)
      }
    }
    .toolbar {
      // Record is its own item, so it reads as the window's one capture
      // action rather than sharing a capsule with Sources.
      ToolbarItem(placement: .primaryAction) { captureButton }
      ToolbarItemGroup(placement: .primaryAction) {
        RecorderControls(recorder: liveRecording, store: store)
      }
      ToolbarItemGroup(placement: .primaryAction) { importButton }
      ToolbarItem(placement: .primaryAction) {
        Button { setSourcesVisible(!showsSources) } label: {
          Label("Sources", systemImage: "line.3.horizontal")
            .labelStyle(.iconOnly)
            .frame(width: 24, height: 24)
        }
        .disabled(!canChooseSources)
        .accessibilityValue(showsSources ? "Expanded" : "Collapsed")
        .help(showsSources ? "Hide recording sources" : "Show recording sources")
      }
    }
    .onChange(of: canChooseSources) { enabled in
      if !enabled { setSourcesVisible(false) }
    }
    .onAppear {
      store.refresh()
      AppTelemetry.runtimeSceneAppeared("primary", session: store.currentSession)
      let library = store
      suggestions.onTitleStored = { library.refresh() }
      // Selection is published state. Applying it on the next turn keeps the
      // first library layout from redrawing inside its own appearance pass.
      Task { @MainActor in
        synchronizeSelection(preferCurrentSession: navigation.selectedSessionId == nil)
      }
    }
    .onChange(of: selectableCurrentSessionId) { _ in
      synchronizeSelection(preferCurrentSession: false)
    }
    .onChange(of: store.savedSessions.map(\.sessionId)) { _ in
      synchronizeSelection(preferCurrentSession: false)
    }
    .onReceive(store.$library.map(\.history).removeDuplicates()) { sessions in
      suggestions.considerLibrary(sessions)
    }
    .onReceive(liveRecording.liveCaptions.$lines) { lines in
      guard let sessionId = store.currentSession?.sessionId, liveRecording.canStop else { return }
      suggestions.considerLive(sessionId: sessionId, lines: lines)
    }
    .onChange(of: importedMediaAuthority.importedSessionId) { importedSessionId in
      navigation.acceptImportedConversation(
        importedSessionId,
        savedSessionIds: store.savedSessions.map(\.sessionId)
      )
    }
    .task(id: librarySearch.query) {
      await transcripts.search(librarySearch.query)
    }
    .onChange(of: selectedSessionId) { selectedSessionId in
      if MainWorkspaceSelection.shouldStopDetachedPlayback(
        activePlaybackSessionId: recoveredSessions.activePlaybackSessionId,
        selectedSessionId: selectedSessionId
      ) {
        recoveredSessions.stopPlayback()
      }
    }
    .background {
      #if DEBUG
        if isSceneVerification { VerificationSettingsTrigger() }
      #endif
    }
  }

  // MARK: Detail

  /// The selected document fills the column from the toolbar down; the
  /// window's notices sit inside it, in the document's notice position.
  @ViewBuilder private var document: some View {
    if let selectedSession {
      if selectedSession.sessionId == store.currentSession?.sessionId,
        selectedSession.lifecycle != .interrupted
      {
        CompactLiveView(
          store: store, liveRecording: liveRecording, context: context,
          actions: actions, notices: windowNotices)
      } else {
        ConversationWorkspaceView(
          session: selectedSession,
          store: store,
          playbackController: recoveredSessions,
          transcripts: transcripts,
          speech: speech,
          scheduler: scheduler,
          reference: store.library.references[selectedSession.sessionId],
          audioReviewRequest: navigation.audioReviewRequest,
          canStartNewRecording: recordingReady,
          newRecordingTitle: MenuBarContent.recordTitle(
            lifecycle: .interrupted, summary: liveRecording.sourceSelectionPresentation.summary),
          newRecordingUnavailableReason: importedMediaAuthority.isBusy
            ? "Wait for the current import to finish before starting a new recording."
            : liveRecording.isLaunchRecoveryPending()
              ? liveRecording.readinessText
              : liveRecording.microphoneInputs?.unavailableMessage
                ?? "Finish the current recording action before starting a new recording.",
          onStartNewRecording: startRecording,
          loadRecorderEvents: { (try? liveRecording.detail(sessionId: $0).events) ?? [] },
          suggestions: suggestions,
          exportDestination: exportTranscriptDestination,
          windowNotices: windowNotices
        )
        .id(selectedSession.sessionId)
      }
    } else {
      EmptyConversationWorkspace(
        canRecord: recordingReady,
        canImport: canImport,
        hasConversations: !store.library.isEmpty,
        sourceSummary: liveRecording.sourceSelectionPresentation.summary,
        notices: windowNotices,
        onRecord: startRecording,
        onImport: { importedMediaAuthority.chooseAndImport() },
        onOpenPackage: openPackageAction
      )
    }
  }

  private var detail: some View {
    document
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(Interview.paper)
      .overlay(alignment: .bottom) {
        // Pending rename and deletion are published after the first layout.
        // These strips are created with it and reveal their own controls.
        VStack(spacing: 0) {
          RenameConfirmationMount(store: store)
            .frame(maxWidth: .infinity)
          DeletionConfirmationMount(transcripts: transcripts) {
            store.refresh()
          }
          .frame(maxWidth: .infinity)
        }
      }
  }

  // MARK: Toolbar

  /// Record, or Stop and Save in its place while recording.
  @ViewBuilder private var captureButton: some View {
    if liveRecording.canStop {
      HostedButton(
        title: ConversationControlLabels.stopAndSave, symbol: "stop.fill",
        identifier: "Toolbar stop", shortcut: ConversationControlLabels.stopShortcut
      ) {
        Task {
          await liveRecording.stop()
          store.refresh()
        }
      }
    } else {
      let title = MenuBarContent.recordTitle(
        lifecycle: nil, summary: liveRecording.sourceSelectionPresentation.summary)
      HostedButton(
        title: title, identifier: "Toolbar record",
        shortcut: ConversationControlLabels.recordShortcut,
        help: "Record \(liveRecording.captureSelection.recordedAudio)", style: .record,
        isEnabled: recordingReady, action: startRecording)
        .accessibilityLabel(title)
    }
  }

  @ViewBuilder
  private var importButton: some View {
    if importedMediaAuthority.hasPendingAudioImports
      || !importedMediaAuthority.failedImports.isEmpty
    {
      ImportBatchStatus(imports: importedMediaAuthority, canResume: liveRecording.canStart)
    }
    if !importedMediaAuthority.hasPendingAudioImports, importedMediaAuthority.canOpenPackages {
      Menu(
        importedMediaAuthority.isBusy ? "Importing…" : "Import",
        systemImage: "square.and.arrow.down"
      ) {
        Button("Audio Files…", systemImage: "waveform") {
          importedMediaAuthority.chooseAndImport()
        }
        .disabled(!canImport)
        openPackageButton
      }
      .disabled(!canImport)
      .help(
        canImport
          ? ImportedMediaAuthorityAdapter.importLimitHelp
          : liveRecording.isLaunchRecoveryPending()
            ? "Wait for the check of recordings from the last session to finish before importing audio"
            : "Wait for the current recording action to finish before importing audio"
      )
    }
  }

  private var openPackageAction: (@MainActor () -> Void)? {
    guard importedMediaAuthority.canOpenPackages else { return nil }
    let authority = importedMediaAuthority
    return { authority.chooseAndOpenPackage() }
  }

  private var openPackageButton: some View {
    Button("Open Portable Package…", systemImage: "shippingbox") {
      importedMediaAuthority.chooseAndOpenPackage()
    }
    .keyboardShortcut("o", modifiers: .command)
    .disabled(!canImport)
    .help(
      canImport
        ? ImportedMediaAuthorityAdapter.portablePackageHelp
        : ImportedMediaAuthorityAdapter.portablePackageWaitHelp
    )
  }

  private var canImport: Bool {
    canRecord && !importedMediaAuthority.hasPendingAudioImports
  }

  // MARK: Notices

  private var windowNotices: WindowNotices {
    var others = [WorkspaceNotice]()
    if let message = store.errorMessage {
      others.append(.init(id: "library", message: message, isFailure: true))
    }
    if let message = recoveredSessions.errorMessage,
      recoveredSessions.errorSessionId == nil
    {
      others.append(.init(id: "playback", message: message, isFailure: true))
    }
    if importedMediaAuthority.phase == .failed,
      let message = importedMediaAuthority.statusMessage
    {
      others.append(.init(id: "import", message: message, isFailure: true))
    } else if others.isEmpty, importedMediaAuthority.pendingAudioImport == nil,
      let message = importedMediaAuthority.statusMessage
    {
      others.append(.init(id: "import", message: message, isFailure: false))
    }
    if let message = transcripts.message {
      others.append(
        .init(id: "transcripts", message: message, isFailure: transcripts.messageIsFailure))
    }
    var edit: WorkspaceNotice?
    if let message = store.editMessage, store.pendingRename == nil {
      edit = .init(id: "edit", message: message, isFailure: store.editMessageIsFailure)
    }
    if others.isEmpty, edit == nil, liveRecording.phase == .saved,
      selectedSessionId == liveRecording.lastSavedSessionId,
      let message = liveRecording.mixdownStatus
    {
      others.append(.init(id: "mixdown", message: message, isFailure: false))
    }
    return WindowNotices(
      recordingProblem: liveRecording.errorMessage, edit: edit, others: others)
  }

  // MARK: Actions

  private func startRecording() {
    Task {
      await liveRecording.start()
      if liveRecording.canStop, let sessionId = liveRecording.activeSessionId {
        navigation.followRecording(sessionId, visibleSessionId: selectableCurrentSessionId)
      }
      store.refresh()
    }
  }

  private func openSearchHit(_ hit: NativeTranscriptSearchHit) {
    navigation.select(hit.sessionId)
    if let session = store.savedSessions.first(where: {
      $0.sessionId == hit.sessionId
    }) {
      recoveredSessions.playTranscriptSearchHit(hit, in: session)
    }
  }

  /// Selection lands only on sessions the sidebar lists. An attempt that
  /// never recorded has no row of its own; a failed start stays in the
  /// window's problem banner instead.
  private func synchronizeSelection(preferCurrentSession: Bool) {
    navigation.synchronize(
      currentSessionId: selectableCurrentSessionId,
      savedSessionIds: store.savedSessions.filter { !$0.didNotRecord }.map(\.sessionId),
      preferCurrentSession: preferCurrentSession
    )
  }
}

/// The window before any conversation is chosen: one sentence about what
/// Open Scribe does, and the two ways to begin.
private struct EmptyConversationWorkspace: View {
  let canRecord: Bool
  let canImport: Bool
  let hasConversations: Bool
  let sourceSummary: String
  let notices: WindowNotices
  let onRecord: @MainActor () -> Void
  let onImport: @MainActor () -> Void
  let onOpenPackage: (@MainActor () -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text(hasConversations ? "Choose a conversation" : "Start a conversation")
        .font(Interview.title(34))
        .foregroundStyle(Interview.ink)
        .accessibilityAddTraits(.isHeader)
      Text(
        "Record a conversation or import audio to play, transcribe, and review on this Mac."
      )
      .font(Interview.speech())
      .foregroundStyle(Interview.quiet)
      .lineSpacing(Interview.speechLineSpacing)
      .fixedSize(horizontal: false, vertical: true)
      Text("Recording sources: \(sourceSummary)")
        .font(Interview.meta)
        .foregroundStyle(Interview.quiet)
        .fixedSize(horizontal: false, vertical: true)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) { startActions }
        VStack(alignment: .leading, spacing: 8) { startActions }
      }
      .padding(.top, 6)
      WindowNoticeList(notices: notices)
      if let onOpenPackage {
        HostedButton(
          title: ConversationControlLabels.portablePackage, identifier: "Open portable package",
          help: canImport
            ? ImportedMediaAuthorityAdapter.portablePackageHelp
            : ImportedMediaAuthorityAdapter.portablePackageWaitHelp,
          isEnabled: canImport, action: onOpenPackage)
      }
      Text("You can also drop an audio file (M4A or CAF) anywhere in this window.")
        .font(Interview.meta)
        .foregroundStyle(Interview.quiet)
    }
    .frame(maxWidth: 520, alignment: .leading)
    .padding(40)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder private var startActions: some View {
    HostedButton(
      title: ConversationControlLabels.record, identifier: "Record conversation",
      style: .record, isEnabled: canRecord, action: onRecord)
    HostedButton(
      title: "Import Audio…", identifier: "Empty workspace audio import",
      style: .large, isEnabled: canImport, action: onImport)
  }
}
