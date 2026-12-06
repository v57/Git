import ComponentKit
import GitKit
import GitRemote
import GitUI
import SwiftUI
import VaultUI

/// A repository under the kit's bar: its live title says which branch and what's running; Sync (Fetch, Pull or Push,
/// whichever is useful) and the branch menu lead the bar on iPad and sit in the bottom bar on iPhone. Under it,
/// Changes (the files and the commit composer) or History, each file and commit a push away.
struct RepositoryScreen: View {
  let source: RepositorySource
  @State private var model: RepositoryModel
  @State private var pane = Pane.changes
  @State private var showsNewBranch = false
  #if DEBUG
    /// `GIT_DEBUG_SHOW`'s `diff:<path>` and `commit:<index>`, pushed once the repository is open.
    @State private var debugDiff: DiffRoute?
    @State private var debugCommit: Commit?
  #endif
  @Environment(\.kitIdiom) private var idiom
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.openURL) private var openURL
  @Environment(VaultProfileRequest.self) private var profiles

  enum Pane: Hashable {
    case changes, history
  }

  init(source: RepositorySource) {
    self.source = source
    _model = State(initialValue: RepositoryModel(source: source))
  }

  var body: some View {
    Group {
      switch model.phase {
      case .connecting(let message):
        EmptyState(systemImage: "desktopcomputer", title: message, status: .working) {
          lastSeen
        } actions: {}
      case .failed(let message):
        EmptyState(
          systemImage: "exclamationmark.triangle", title: "Couldn’t Open \(source.name)", message: message,
          status: .failed(nil)
        ) {
          lastSeen
        } actions: {
          Button("Try Again", systemImage: "arrow.clockwise") { Task { await model.open() } }
            .buttonStyle(.kit)
        }
      case .ready:
        content
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.kitWindow)
    .kitPane(.content)
    .kitToolbar(source.name, title: {
      RepositoryTitle(model: model)
    }) {
      if idiom != .phone, model.phase == .ready {
        SyncTools(model: model)
        BranchTools(model: model, showsNewBranch: $showsNewBranch)
      }
    }
    .modifier(PhoneRepositoryBar(model: idiom == .phone && model.phase == .ready ? model : nil, showsNewBranch: $showsNewBranch))
    .navigationBarBackButtonHidden(true)
    .navigationDestination(for: DiffRoute.self) { route in DiffScreen(model: model, opened: route) }
    .navigationDestination(for: Commit.self) { commit in CommitScreen(model: model, commit: commit) }
    #if DEBUG
      .navigationDestination(item: $debugDiff) { DiffScreen(model: model, opened: $0) }
      .navigationDestination(item: $debugCommit) { CommitScreen(model: model, commit: $0) }
    #endif
    .kitSheet(isPresented: $showsNewBranch) { NewBranchSheet(model: model) }
    .kitNotice(item: $model.failure, title: \.title, message: \.message) { failure in
      // The security level kept a remote off HTTPS and its move to SSH didn't work: what to do instead.
      guard let refusal = failure.refusal else { return [] }
      return RefusalChoices.buttons(refusal, retry: failure.retryOverHTTPS, openURL: openURL)
    }
    .kitConfirmation(
      "Couldn’t \(model.httpsOffer?.action.title ?? "Sync") over SSH",
      isPresented: .init(get: { model.httpsOffer != nil }, set: { if !$0 { model.httpsOffer = nil } }),
      message: httpsMessage, confirm: "Switch and \(model.httpsOffer?.action.title ?? "Sync")", role: nil
    ) {
      if let offer = model.httpsOffer { Task { await model.acceptHTTPS(offer) } }
    }
    .task {
      model.profiles = profiles
      await model.open()
      Task { await model.autoFetchIfDue() }
      #if DEBUG
        await DebugLaunch.attach(to: model, pane: $pane, diff: $debugDiff, commit: $debugCommit)
      #endif
      await model.keepFresh()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { Task { await model.refresh() } }
    }
    .onDisappear { model.close() }
  }

  /// How its device last saw it (the vault's status), while it connects and when it can't.
  @ViewBuilder private var lastSeen: some View {
    if case .remote(let repository) = source, let lastSeen = repository.lastSeen {
      LastSeenChanges(device: lastSeen.device, status: lastSeen.status, date: repository.lastSeenDate).padding(.top, 8)
    }
  }

  private var httpsMessage: String? {
    guard let offer = model.httpsOffer else { return nil }
    let device = model.target?.name ?? String(localized: "This device")
    let reason = offer.reason.split(separator: "\n").first.map(String.init) ?? ""
    let action = offer.action.title.lowercased()
    var lines = [
      String(localized: "\(device) couldn’t sign in to \(offer.remote.host) over SSH: \(reason)"),
      String(localized: "Switch \(offer.remote.remote) to \(offer.remote.url) and \(action) again?"),
    ]
    if GitCredentials.credential(for: offer.remote.host) == nil {
      lines.append(
        offer.remote.host == "github.com"
          ? String(localized: "Git isn’t signed in to GitHub with full access here, so this needs \(device)’s own git credentials. You can sign in under Settings.")
          : String(localized: "This needs \(device)’s own git credentials."))
    }
    return lines.joined(separator: "\n\n")
  }

  private var content: some View {
    // The pane scrolls on under the banner and the switch, the window's ground fading behind them.
    Group {
      switch pane {
      case .changes: ChangesPane(model: model)
      case .history: HistoryPane(model: model)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .kitEdgeBar(.top) {
      VStack(alignment: .leading, spacing: 12) {
        if model.isRemote {
          OtherDeviceSecurityBanner().padding(.horizontal, KitMetrics.gutter + 4)
        }
        KitSegmented(
          selection: $pane,
          segments: [
            KitSegment(
              "Changes", value: .changes, count: (model.status?.changeCount).flatMap { $0 == 0 ? nil : $0 }),
            KitSegment("History", value: .history),
          ]
        )
        .kitSegmentedStyle(idiom == .phone ? .wide : .automatic)
        .padding(.horizontal, KitMetrics.gutter + 4)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.top, 8)
      .padding(.bottom, 12)
    }
  }
}

/// The repository's name over its branch and where it is ("main · ↑2 · on studio-mac"), or what's running and its
/// latest progress line; the live icon shows the state.
struct RepositoryTitle: View {
  let model: RepositoryModel

  var body: some View {
    KitTitle(model.source.name, meta: meta, systemImage: "arrow.triangle.branch", hue: .orange, status: status)
  }

  private var status: WorkStatus {
    switch model.phase {
    case .connecting: return .working
    case .failed: return .failed(nil)
    case .ready: return model.isBusy ? .working : .idle
    }
  }

  private var meta: [String] {
    switch model.phase {
    case .connecting(let message): return [message]
    case .failed: return ["Couldn’t open"]
    case .ready: break
    }
    if let activity = model.activity { return [model.progress ?? activity] }
    var parts: [String] = []
    if let status = model.status {
      parts.append(status.branch ?? (status.isDetached ? "Detached HEAD" : "No branch"))
      if status.ahead > 0 { parts.append("↑\(status.ahead)") }
      if status.behind > 0 { parts.append("↓\(status.behind)") }
    }
    switch model.source {
    case .local: parts.append("on this device")
    case .remote: if let target = model.target { parts.append("on \(target.name)") }
    }
    return parts
  }
}

/// Sync: one button that fetches, pulls or pushes, whichever is useful now, with the counts it moves.
struct SyncTools: View {
  let model: RepositoryModel

  var body: some View {
    let action = model.syncAction
    ToolGroup {
      Button {
        Task { await model.sync(action) }
      } label: {
        Label(title(action), systemImage: action.systemImage)
      }
      .disabled(model.isBusy || !model.hasRemote || (model.isRemote && GitSecurity.level.otherDeviceRefusal != nil))
    }
  }

  private func title(_ action: RepositoryModel.SyncAction) -> String {
    guard let status = model.status else { return action.title }
    switch action {
    case .pull: return String(localized: "Pull \(status.behind)")
    case .push: return status.upstream == nil ? String(localized: "Publish") : String(localized: "Push \(status.ahead)")
    case .fetch: return String(localized: "Fetch")
    }
  }
}

/// The current branch as a kit menu: switch to another (a remote one becomes a local branch tracking it), or create
/// one.
struct BranchTools: View {
  let model: RepositoryModel
  @Binding var showsNewBranch: Bool
  @State private var showsBranches = false

  var body: some View {
    ToolGroup {
      Button {
        showsBranches = true
      } label: {
        Label(model.status?.branch ?? "Branch", systemImage: "arrow.triangle.branch")
      }
      .disabled(model.isBusy)
      .kitMenu(isPresented: $showsBranches) {
        KitMenuSection("Branches") {
          KitMenuOptions(
            selection: Binding(
              get: { model.localBranches.first(where: \.isCurrent)?.name },
              set: { name in
                guard let branch = model.localBranches.first(where: { $0.name == name }), !branch.isCurrent else { return }
                Task { await model.switchTo(branch) }
              }),
            segments: model.localBranches.map {
              KitSegment($0.name, value: Optional($0.name), systemImage: "arrow.triangle.branch")
            })
        }
        let local = Set(model.localBranches.map(\.name))
        let remoteOnly = model.remoteBranches.filter { !local.contains($0.localName) && $0.localName != "HEAD" }
        if !remoteOnly.isEmpty {
          KitMenuSection("Remote") {
            ForEach(remoteOnly) { branch in
              Button(branch.name, systemImage: "cloud") { Task { await model.switchTo(branch) } }
            }
          }
        }
        Divider()
        Button("New Branch…", systemImage: "plus") { showsNewBranch = true }
      }
    }
    .lineLimit(1)
  }
}

/// iPhone: Sync and the branch menu in the bottom bar.
private struct PhoneRepositoryBar: ViewModifier {
  let model: RepositoryModel?
  @Binding var showsNewBranch: Bool

  func body(content: Content) -> some View {
    if let model {
      content.kitBottomBar(searchText: nil) {
        BranchTools(model: model, showsNewBranch: $showsNewBranch)
        Spacer(minLength: 0)
        SyncTools(model: model)
      }
    } else {
      content
    }
  }
}

/// A file's diff to push: what changed in the working tree, the index or a commit.
struct DiffRoute: Hashable {
  var target: DiffTarget
  /// The file's change in Changes (for Stage, Unstage and Discard), nil for a commit's file.
  var change: FileChange?
  var kind: ChangeKind
}
