import ComponentKit
import GitHubKit
import GitHubUI
import GitKit
import GitRemote
import GitUI
import SwiftData
import SwiftUI

/// The main window: the sidebar and the open repository's screen.
struct ContentView: View {
  @Environment(RepositoryLibrary.self) private var library
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.modelContext) private var context
  #if DEBUG && os(macOS)
    @Environment(\.openSettings) private var openSettings
  #endif
  @SceneStorage("selectedRepository") private var selectedPath: String?
  @State private var columns = NavigationSplitViewVisibility.all
  /// The repository on screen: the selection once its first status has loaded (`showSelection`).
  @State private var shownPath: String?
  /// Until the first selection is activated: the one the last launch left (`selectedRepository`).
  @State private var restoring = true

  /// The repository whose screen is up; at launch, before one is shown, the selection itself.
  private var screenPath: String? { selectedPath == nil ? nil : shownPath ?? selectedPath }

  /// What the detail column shows, for its page change. One screen for every repository: only what isn't one is
  /// another page.
  private var detailPage: String {
    if library.showsAllRepositories { return "all" }
    guard let path = screenPath else { return "welcome" }
    return library.loadedSession(for: path) == nil ? "connection \(path)" : "repository"
  }

  /// The open screen's colour, its title's.
  private var pageHue: Hue? {
    if library.showsAllRepositories { return .indigo }
    guard let path = screenPath, library.loadedSession(for: path) != nil else { return nil }
    return library.viewState(for: path).mode.screen.hue
  }

  var body: some View {
    @Bindable var library = library
    NavigationSplitView(columnVisibility: $columns) {
      // The sidebar has its own hide button; the kit's toolbar brings a hidden sidebar back.
      SidebarView(selection: $selectedPath, shown: screenPath, columns: $columns)
        .toolbar(removing: .sidebarToggle)
        .kitSidebarColumn()
    } detail: {
      Group {
        if library.showsAllRepositories {
          AllRepositoriesView(selection: $selectedPath)
        } else if let path = screenPath {
          // One screen for every repository: as another comes in, each title, count, card and row animates to its
          // values instead of the whole pane fading.
          if let session = library.loadedSession(for: path) {
            RepositoryScreen(session: session, state: library.viewState(for: path))
          } else {
            // On another device, while it connects or after it couldn't.
            RemoteConnectionScreen(key: path)
          }
        } else {
          // No repository open: the welcome (clone, open, recents) is the main screen.
          RepositoryWelcome()
            .kitToolbar("Git") { EmptyView() } tools: {}
        }
      }
      .kitPageChange(detailPage)
      .kitSidebarToggle(columnVisibility: $columns)
    }
    .kitPageHue(pageHue)
    .kitWindowMinimum(width: 1100, height: 600)
    .onChange(of: library.requestedSelection, initial: true) { _, path in
      guard let path else { return }
      selectedPath = path
      library.requestedSelection = nil
    }
    .focusedSceneValue(\.repositorySession, screenPath.flatMap(library.loadedSession(for:)))
    .focusedSceneValue(\.repositoryViewState, screenPath.map(library.viewState(for:)))
    .kitSheet(isPresented: $library.isClonePresented) { CloneSheet() }
    .onChange(of: library.isCreateRequested) { _, requested in
      guard requested else { return }
      library.isCreateRequested = false
      Task { await library.createRepository(into: context) }
    }
    .task { library.vaultProjects.start(context: context, library: library) }
    .task { await library.autoFetchAtStartup(context: context) }
    // A folder opened in Git (Shell's Open With, `open -a Git <folder>`): added if needed, then shown.
    .onOpenURL { url in
      guard url.isFileURL else { return }
      library.open(url, into: context)
    }
    .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
    .task(id: selectedPath) { await showSelection() }
    .task(id: selectedPath) {
      // The selection the last launch left: one on another device waits for Connect (security audit L15).
      let restored = restoring
      restoring = false
      await library.activate(selectedPath, context: context, connecting: !restored)
      // On its own task: picking another repository doesn't stop a fetch that started.
      if !Task.isCancelled, let path = selectedPath { Task { await library.autoFetchSelected(path) } }
      #if DEBUG
        // A screenshot scene's repository: its screen from the arguments, then the picture.
        let scene = LaunchScene.shared
        if let path = selectedPath, scene.includes(path), let session = library.loadedSession(for: path) {
          await applyLaunchArguments(library.viewState(for: path), session: session)
          scene.loaded(welcome: false)
        }
      #endif
    }
    #if DEBUG
      .task {
        LaunchScene.shared.prepare(library: library, context: context)
        // --all-repositories opens the All Repositories page.
        if LaunchScene.shared.flag("--all-repositories") { library.showsAllRepositories = true }
        // --clone opens the Clone sheet over the window.
        if LaunchScene.shared.flag("--clone") { library.isClonePresented = true }
        // GIT_DEBUG_SELECT=<name> opens that repository on another device (GIT_DEBUG_REMOTE's, or the vault's).
        if let name = ProcessInfo.processInfo.environment["GIT_DEBUG_SELECT"],
          let repository = library.remoteRepositories.first(where: { $0.name == name })
        {
          selectedPath = RepositoryLibrary.remoteKey(repository)
        }
        #if os(macOS)
          // --settings opens the Settings window (`-SettingsPane GitHub` picks its pane).
          if LaunchScene.shared.flag("--settings") { openSettings() }
        #endif
      }
      // The next screenshot scene: its repositories are added again (SidebarView); with --welcome none is opened, so
      // the welcome shows.
      .onChange(of: LaunchScene.shared.generation) {
        selectedPath = nil
      }
    #endif
    .onChange(of: scenePhase) { _, phase in
      guard phase == .active else { return }
      Task {
        if let path = selectedPath { await library.loadedSession(for: path)?.refresh() }
        await library.refreshAllSummaries()
      }
    }
  }

  /// Shows the selected repository. One opened for the first time keeps the previous screen up until its status,
  /// branches and remotes are in (a short while at most), so it doesn't show a loading screen and then fill in.
  private func showSelection() async {
    guard let path = selectedPath else {
      shownPath = nil
      return
    }
    // One on another device shows its connection until its session is in.
    if shownPath != nil, let session = library.loadedSession(for: path) {
      // `activate` (the other task) loads it; the first load ends with the first revision. One the last launch left
      // a snapshot of (`LastState`) shows that at once.
      let deadline = ContinuousClock.now + .milliseconds(400)
      while session.revision == 0, session.status == nil, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
      }
      guard !Task.isCancelled else { return }
    }
    withKitAnimation { shownPath = path }
  }
}

#if DEBUG
  /// `--mode history|changes|stashes`, `--select-change <path>`, `--select-commit <index>`,
  /// `--all-branches`, `--show-publish` and `--show-branches` set the first repository's view state at launch (or a later
  /// screenshot scene's), for screenshots. Returns once the history they ask for has loaded.
  @MainActor private func applyLaunchArguments(
    _ state: RepositoryViewState, session: RepositorySession
  ) async {
    let scene = LaunchScene.shared
    if let mode = scene.value("--mode").flatMap(RepositoryMode.init(rawValue:)) { state.mode = mode }
    if let path = scene.value("--select-change"), let status = session.status {
      if let change = (status.staged + status.unstaged).first(where: { $0.path == path }) {
        state.selectedChanges = [change.id]
      }
      if status.conflicted.contains(where: { $0.path == path }) { state.selectedConflict = path }
    }
    if scene.flag("--show-publish") { state.isPublishPresented = true }
    if scene.flag("--show-branches") { state.isBranchPopoverPresented = true }
    // The index counts HEAD's history, loaded by `activate`.
    if let index = scene.value("--select-commit").flatMap(Int.init), index < session.commits.count {
      state.selectedCommit = session.commits[index].id
    }
    if scene.flag("--all-branches") {
      session.logQuery = LogQuery(allBranches: true)
      // The query reloads the history in a task of its own.
      try? await Task.sleep(for: .milliseconds(50))
      for _ in 0..<100 where session.isLoadingCommits { try? await Task.sleep(for: .milliseconds(50)) }
    }
  }
#endif

/// The open repository: Changes, History, Stashes, or Resolve Conflicts while a merge, rebase,
/// cherry-pick or revert waits, with the matching title and toolbar.
struct RepositoryScreen: View {
  @Environment(RepositoryLibrary.self) private var library
  let session: RepositorySession
  @Bindable var state: RepositoryViewState
  @State private var search = ""
  @State private var gitHubSignIn: GitHubSignInRequest?
  @Environment(GitHubAccount.self) private var gitHub
  @Environment(\.openURL) private var openURL

  private var kind: RepositoryScreenKind {
    switch state.mode {
    case .changes:
      session.status?.operation != nil || state.completedOperation != nil ? .conflicts : .changes
    case .history: .history
    case .stashes: .stashes
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      if session.repository.isRemote {
        OtherDeviceSecurityBanner().padding(.horizontal, KitMetrics.gutter).padding(.top, 8)
      }
      content
    }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      // The commit toast (Undo, Push), for this repository only.
      .kitToasts()
      .kitToolbar(title) { toolbar.titleView } tools: { toolbar.tools }
      // Round the toolbar: its words change with the page's, and the tools both pages have slide to their places.
      .kitPageChange(screenID)
      .modifier(HistorySearch(isOn: kind == .history, text: $search, session: session))
      .onChange(of: session.revision) {
        library.updateSummary(library.key(of: session), from: session)
      }
      // Only a change of mode in this repository, not another repository coming in.
      .onChange(of: ModeChange(state: ObjectIdentifier(state), mode: state.mode)) { old, new in
        if old.state == new.state { state.completedOperation = nil }
      }
      .onChange(of: session.repository.url) { search = session.logQuery.search ?? "" }
      .kitSheet(isPresented: $state.isPublishPresented) { PublishRepositorySheet(session: session) }
      .kitNotice(
        item: .init(get: { session.failure }, set: { session.failure = $0 }), title: \.title,
        message: { $0.shownMessage(branch: session.status?.branch, canPublish: session.unpublishedGitHubRemote != nil) }
      ) { failure in
        // The server has no such repository: create it on GitHub rather than blame the key.
        if failure.missingRemote?.gitHub != nil, session.unpublishedGitHubRemote != nil {
          return [KitConfirmationButton("Publish on GitHub…", isDefault: true) { state.isPublishPresented = true }]
        }
        if failure.missingRemote != nil { return [] }
        // The security level kept a remote off HTTPS and its move to SSH didn't work: what to do instead.
        if let refusal = failure.refusal {
          return RefusalChoices.buttons(refusal, retry: failure.retryOverHTTPS, openURL: openURL)
        }
        // GitHub refuses pushes that change workflows from a token without the workflow scope.
        guard failure.message.contains("workflow"), failure.message.contains("scope") else { return [] }
        return [
          KitConfirmationButton("Grant Access…", isDefault: true) {
            gitHubSignIn = GitHubSignInRequest(
              permissions: gitHub.permissions.union(GitHubPermission.workflows.permissions))
          }
        ]
      }
      .kitSheet(item: $gitHubSignIn) { GitHubSignInSheet(account: gitHub, permissions: $0.permissions) }
      #if DEBUG
        // --github-sign-in opens the GitHub sign-in sheet over the repository.
        .task {
          if LaunchScene.shared.flag("--github-sign-in") {
            gitHubSignIn = GitHubSignInRequest(permissions: gitHub.permissions)
          }
        }
      #endif
  }

  private struct ModeChange: Equatable {
    var state: ObjectIdentifier
    var mode: RepositoryMode
  }

  /// History and Resolve Conflicts are another repository's own screens (their rows and editors hold its state);
  /// Changes and Stashes animate their rows to the new repository's.
  private var screenID: AnyHashable {
    switch kind {
    case .history, .conflicts: [AnyHashable(kind), AnyHashable(session.repository.url)]
    case .changes, .stashes: kind
    }
  }

  /// Once the operation is done, the toolbar goes back to the Changes items.
  private var toolbar: RepositoryToolbar {
    RepositoryToolbar(
      session: session, state: state,
      screen: kind == .conflicts && session.status?.operation == nil ? .changes : kind,
      title: title, meta: subtitle, search: kind == .history ? $search : nil)
  }

  @ViewBuilder
  private var content: some View {
    switch kind {
    case .changes: ChangesScreen(session: session, state: state)
    case .history: HistoryScreen(session: session, state: state)
    case .stashes: StashesScreen(session: session)
    case .conflicts: ConflictsScreen(session: session, state: state)
    }
  }

  private var title: String {
    kind == .conflicts && state.completedOperation == nil ? String(localized: "Resolve Conflicts") : state.mode.title
  }

  private var subtitle: [String] {
    if kind == .conflicts, let operation = session.status?.operation {
      return [OperationText.title(operation, source: session.operationSource, branch: session.status?.branch)]
    }
    // A repository on another device says which.
    let device = library.remoteTargets[library.key(of: session)].map { "on \($0.name)" }
    return (device.map { [$0] } ?? []) + modeSubtitle
  }

  private var modeSubtitle: [String] {
    // Until the status is in, the sidebar's summary of the repository.
    let summary = session.status.map(RepositorySummary.init) ?? library.summaries[library.key(of: session)]
    let branch = summary?.branch ?? summary?.headOID.map { String($0.prefix(7)) } ?? String(localized: "No commits")
    switch state.mode {
    case .changes:
      let count = summary?.changeCount ?? 0
      return [branch, count == 0 ? String(localized: "clean") : String(localized: "\(count) changed files")] + missing
    case .history, .stashes:
      var parts = [branch]
      if let ahead = summary?.ahead, ahead > 0 { parts.append(String(localized: "\(ahead) commits to push")) }
      if let behind = summary?.behind, behind > 0 { parts.append(String(localized: "\(behind) to pull")) }
      if parts.count == 1 && missing.isEmpty {
        parts.append(summary?.hasUpstream == true ? String(localized: "up to date") : String(localized: "not published"))
      }
      return parts + missing
    }
  }

  /// "not on GitHub yet", when the last fetch, pull or push found the remote's repository missing.
  private var missing: [String] {
    session.missingRemotes.first.map { [MissingRemoteNotice.status($0)] } ?? []
  }
}

/// History's search (the field is in the toolbar): message, author or hash, as you type.
private struct HistorySearch: ViewModifier {
  let isOn: Bool
  @Binding var text: String
  let session: RepositorySession

  /// The same view whether the search is on or not: another one would be a new screen, and the old page would go
  /// without its change.
  func body(content: Content) -> some View {
    content
      .task(id: Query(isOn: isOn, text: text)) {
        guard isOn else { return }
        // Search as you type, after a short pause.
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        var query = session.logQuery
        query.search = trimmed.isEmpty ? nil : trimmed
        // Nothing typed is no other search: a changed query loads the history again.
        if !trimmed.isEmpty { query.searchField = .any }
        if query != session.logQuery { session.logQuery = query }
      }
      .onChange(of: isOn, initial: true) { if isOn { text = session.logQuery.search ?? "" } }
  }

  private struct Query: Equatable {
    var isOn: Bool
    var text: String
  }
}

/// Titles for an operation in progress: "Merging feature into main".
enum OperationText {
  static func title(_ operation: RepositoryOperation, source: String?, branch: String?) -> String {
    switch (operation, source) {
    case (.merge, let source?):
      branch.map { String(localized: "Merging \(source) into \($0)") } ?? String(localized: "Merging \(source)")
    case (.rebase, let source?): String(localized: "Rebasing \(source)")
    case (.cherryPick, let source?): String(localized: "Cherry-picking \(source)")
    case (.revert, let source?): String(localized: "Reverting \(source)")
    default: operation.title
    }
  }
}

extension RepositorySession.Failure {
  /// The message, with what the notice's choices do when the security level refused, or what's missing when the
  /// server has no such repository.
  fileprivate func shownMessage(branch: String?, canPublish: Bool) -> String {
    if let missingRemote {
      return MissingRemoteNotice.message(missingRemote, branch: branch, canPublish: canPublish)
    }
    return refusal.map(RefusalChoices.message) ?? message
  }
}
