import Foundation
import Observation

/// Observable state of one repository for a UI: status, branches, stashes and paged history,
/// kept current by a file watcher. Every action refreshes afterwards and reports failures through
/// `error` instead of throwing.
@MainActor @Observable
public final class RepositorySession {
  public enum Activity: Sendable, Hashable {
    case staging, discarding, committing, fetching, pulling, pushing, switchingBranch, stashing,
      continuing, aborting, reverting, resetting, tagging, merging, resolving, checkingOut,
      cherryPicking, squashing, deletingBranch

    /// Whether it can make a commit, so git needs to know who commits (a merge or pull may only fast-forward).
    public var canCommit: Bool {
      switch self {
      case .committing, .stashing, .reverting, .cherryPicking, .squashing, .continuing, .merging, .pulling: true
      default: false
      }
    }

    /// Whether it always makes a commit when it succeeds.
    public var alwaysCommits: Bool { canCommit && self != .merging && self != .pulling }

    public var title: String {
      switch self {
      case .staging: String(localized: "Staging…")
      case .discarding: String(localized: "Discarding…")
      case .committing: String(localized: "Committing…")
      case .fetching: String(localized: "Fetching…")
      case .pulling: String(localized: "Pulling…")
      case .pushing: String(localized: "Pushing…")
      case .switchingBranch: String(localized: "Switching branch…")
      case .stashing: String(localized: "Stashing…")
      case .continuing: String(localized: "Continuing…")
      case .aborting: String(localized: "Aborting…")
      case .reverting: String(localized: "Reverting…")
      case .resetting: String(localized: "Resetting…")
      case .tagging: String(localized: "Tagging…")
      case .merging: String(localized: "Merging…")
      case .resolving: String(localized: "Resolving…")
      case .checkingOut: String(localized: "Checking out…")
      case .cherryPicking: String(localized: "Cherry-picking…")
      case .squashing: String(localized: "Squashing…")
      case .deletingBranch: String(localized: "Deleting branch…")
      }
    }
  }

  /// A failure to show to the user.
  public struct Failure: Identifiable, Sendable {
    public let id = UUID()
    public var title: String
    public var message: String
    /// What the security level refused, when that's why: the app offers what to do instead.
    public var refusal: GitNetworkRefusal?
    /// Runs the same action again over HTTPS, this time only, when `refusal` offers it.
    public var retryOverHTTPS: (@MainActor @Sendable () async -> Void)?
    /// The remote whose server said it has no such repository, when that's why: the app offers to create it (Publish
    /// on GitHub) instead of advice about keys.
    public var missingRemote: MissingRemote?

    public init(
      title: String, message: String, refusal: GitNetworkRefusal? = nil,
      retryOverHTTPS: (@MainActor @Sendable () async -> Void)? = nil, missingRemote: MissingRemote? = nil
    ) {
      self.title = title
      self.message = message
      self.refusal = refusal
      self.retryOverHTTPS = retryOverHTTPS
      self.missingRemote = missingRemote
    }
  }

  /// What the session showed last, for an app to save and show again at its next launch while the first refresh looks
  /// again (`restore`): the changes, their line counts, the branches and the remotes, which rarely change in between.
  public struct Snapshot: Codable, Sendable, Hashable {
    public var status: WorkingTreeStatus
    public var lineCounts: [FileChange.ID: LineCounts]
    public var branches: [Branch]
    public var remotes: [String]
    /// `missingRemotes`; nil in snapshots saved before it.
    public var missingRemotes: [MissingRemote]?

    public init(
      status: WorkingTreeStatus, lineCounts: [FileChange.ID: LineCounts] = [:], branches: [Branch] = [],
      remotes: [String] = [], missingRemotes: [MissingRemote]? = nil
    ) {
      self.status = status
      self.lineCounts = lineCounts
      self.branches = branches
      self.remotes = remotes
      self.missingRemotes = missingRemotes
    }
  }

  /// The loaded state to save; nil before the first load.
  public var snapshot: Snapshot? {
    status.map {
      Snapshot(
        status: $0, lineCounts: lineCounts, branches: branches, remotes: remotes,
        missingRemotes: missingRemotes.isEmpty ? nil : missingRemotes)
    }
  }

  /// Shows a saved snapshot until the first refresh replaces it. Nothing once the session has loaded.
  public func restore(_ snapshot: Snapshot) {
    guard status == nil else { return }
    status = snapshot.status
    lineCounts = snapshot.lineCounts
    branches = snapshot.branches
    remotes = snapshot.remotes
    missingRemotes = snapshot.missingRemotes ?? []
  }

  public let repository: Repository
  public private(set) var status: WorkingTreeStatus?
  public private(set) var branches: [Branch] = []
  public private(set) var stashes: [Stash] = []
  public private(set) var tags: [Tag] = []
  /// Lines added and removed per changed file, keyed by `FileChange.id`.
  public private(set) var lineCounts: [FileChange.ID: LineCounts] = [:]
  public private(set) var remotes: [String] = []
  /// Remotes whose server said, on the last fetch, pull or push, that it has no such repository: not created there
  /// yet. A successful fetch, pull or push forgets them, and so does a refresh for a remote gone or given another
  /// address. Nothing asks the server on its own.
  public private(set) var missingRemotes: [MissingRemote] = []
  public private(set) var worktrees: [Worktree] = []
  /// The commit HEAD points to.
  public private(set) var headCommit: Commit?
  /// Commits on HEAD that aren't pushed (to the upstream, or to any remote without one).
  public private(set) var unpushed: Set<String> = []
  public private(set) var lastFetched: Date?
  public private(set) var deletingBranches: Set<Branch.ID> = []
  public private(set) var commits: [Commit] = []
  /// The branch graph, one row per commit, when the history isn't filtered.
  public private(set) var graph: [GraphRow] = []
  /// What the operation in progress brings in, e.g. the branch being merged.
  public private(set) var operationSource: String?
  public private(set) var hasMoreCommits = true
  public private(set) var isLoadingCommits = false
  public private(set) var isRefreshing = false
  /// Increments after every refresh, so views can reload diffs that may have changed.
  public private(set) var revision = 0
  public private(set) var activity: Activity?
  /// The latest `--progress` line of a running fetch, pull or push.
  public private(set) var progress: String?
  public var failure: Failure?

  /// Who commits: asked before each action that can make a commit (`Activity.canCommit`), with that action. It returns
  /// the environment git runs the action with (an author and committer, `GIT_AUTHOR_NAME`, …; empty for git's own
  /// settings), or nil to cancel the action without a failure (the user closed the app's Your Name sheet). Unset, git's
  /// own settings name who commits.
  @ObservationIgnored public var identity: (@MainActor (Activity) async -> [String: String]?)?

  /// Which commits the history shows; changing it reloads the first page.
  public var logQuery = LogQuery() {
    didSet { if logQuery != oldValue { Task { await reloadHistory() } } }
  }

  public static let pageSize = 200

  private var watcher: RepositoryWatcher?
  /// Git on another machine: nothing here to watch, so the session looks again every few seconds instead.
  private var poller: Task<Void, Never>?
  /// How often a session whose git runs elsewhere looks again.
  public static let remotePollInterval: Duration = .seconds(5)
  private var refreshAgain = false
  private var refreshTask: Task<Void, Never>?
  private var historyGeneration = 0
  private var historyKey: String?

  public init(repository: Repository) {
    self.repository = repository
  }

  public convenience init(url: URL) {
    self.init(repository: Repository(url: url))
  }

  public var localBranches: [Branch] { branches.filter { !$0.isRemote } }
  public var remoteBranches: [Branch] { branches.filter(\.isRemote) }
  public var currentBranch: Branch? { branches.first(where: \.isCurrent) }
  /// Local branches with commits the current branch doesn't have.
  public var branchesAheadOfHead: [Branch] {
    localBranches.filter { !$0.isCurrent && ($0.aheadOfHead ?? 0) > 0 }
  }
  /// The branch checked out in another worktree, if any.
  public func worktree(for branch: Branch) -> Worktree? {
    worktrees.first { $0.branch == branch.name && !$0.isCurrent }
  }
  public func upstream(of branch: Branch) -> Branch? {
    guard let upstream = branch.upstream, !branch.isUpstreamGone else { return nil }
    return remoteBranches.first { $0.name == upstream }
  }
  public var isBusy: Bool { activity != nil }

  // MARK: Lifecycle

  /// Loads the state and starts watching the file system.
  public func activate() async {
    if repository.isRemote {
      // Git on another machine: its files aren't here to watch (a folder of the same path here is another one), so
      // the session looks again every few seconds while nothing runs.
      if poller == nil {
        poller = Task { [weak self] in
          while !Task.isCancelled {
            try? await Task.sleep(for: Self.remotePollInterval)
            guard !Task.isCancelled, let self else { return }
            if !self.isBusy { await self.refresh() }
          }
        }
      }
    } else if watcher == nil {
      var paths = [repository.url]
      if let gitDir = try? await repository.gitDirectory(),
        !gitDir.path.hasPrefix(repository.url.path + "/")
      {
        paths.append(gitDir)
      }
      let watcher = RepositoryWatcher(paths: paths, latency: 0.4) { [weak self] in
        Task { @MainActor in await self?.refresh() }
      }
      watcher.start()
      self.watcher = watcher
    }
    await refresh()
  }

  /// Stops watching. The loaded state stays.
  public func deactivate() {
    watcher?.stop()
    watcher = nil
    poller?.cancel()
    poller = nil
  }

  // MARK: Refresh

  /// Reloads status, branches, stashes and remotes; reloads history when HEAD or refs moved.
  /// A call during a refresh asks for one more pass and returns when that pass is done, so the
  /// state is current when any caller resumes.
  public func refresh() async {
    if let refreshTask {
      refreshAgain = true
      await refreshTask.value
      return
    }
    let task = Task {
      repeat {
        refreshAgain = false
        await load()
      } while refreshAgain
    }
    refreshTask = task
    isRefreshing = true
    await task.value
    refreshTask = nil
    isRefreshing = false
  }

  private func load() async {
    let repository = repository
    async let status = repository.status()
    async let branches = repository.branches()
    async let stashes = repository.stashes()
    async let remotes = repository.remotes()
    async let worktrees = repository.worktrees()
    async let unpushed = repository.unpushedCommits()
    async let head = repository.log(limit: 1)
    async let lastFetched = repository.lastFetchDate()
    async let tags = repository.tags()
    do {
      let newStatus = try await status
      if let operation = newStatus.operation {
        if operation != self.status?.operation || operationSource == nil {
          operationSource = await repository.operationSource(operation)
        }
      } else {
        operationSource = nil
      }
      self.status = newStatus
      let untracked = newStatus.unstaged.filter { $0.kind == .untracked }.map(\.path)
      if let counts = try? await repository.lineCounts(untracked: untracked) {
        var byID: [FileChange.ID: LineCounts] = [:]
        for change in newStatus.staged { byID[change.id] = counts.staged[change.path] }
        for change in newStatus.unstaged { byID[change.id] = counts.unstaged[change.path] }
        lineCounts = byID
      }
      self.tags = (try? await tags) ?? []
      self.branches = (try? await branches) ?? []
      self.stashes = (try? await stashes) ?? []
      self.remotes = (try? await remotes) ?? []
      await dropChangedMissingRemotes()
      self.worktrees = (try? await worktrees) ?? []
      self.unpushed = (try? await unpushed) ?? []
      self.headCommit = (try? await head)?.first
      self.lastFetched = await lastFetched
      revision += 1
      let key = ([newStatus.headOID ?? "-"] + self.branches.map { "\($0.refName)=\($0.sha)" })
        .joined(separator: ",")
      if key != historyKey {
        historyKey = key
        await refreshHistory()
      }
    } catch {
      _ = try? await branches
      _ = try? await stashes
      _ = try? await remotes
      _ = try? await worktrees
      _ = try? await unpushed
      _ = try? await head
      _ = await lastFetched
      _ = try? await tags
      report(error, title: String(localized: "Couldn't read the repository"))
    }
  }

  // MARK: Missing remotes

  /// The missing remote `name`, if its server said so.
  public func missingRemote(named name: String) -> MissingRemote? {
    missingRemotes.first { $0.name == name }
  }

  /// Forgets marks for remotes that are gone or point somewhere else now.
  private func dropChangedMissingRemotes() async {
    guard !missingRemotes.isEmpty else { return }
    var kept: [MissingRemote] = []
    for missing in missingRemotes where remotes.contains(missing.name) {
      if (try? await repository.remoteURL(missing.name)) == missing.url { kept.append(missing) }
    }
    if kept != missingRemotes { missingRemotes = kept }
  }

  /// The remote a fetch, pull or push failed on because its server has no such repository, or nil when `error` says
  /// something else (a refused key or token, the network). A refusal names it; git's words are matched to the remote
  /// whose address they quote, else the current branch's push remote.
  private func missingRemote(in error: any Error) async -> MissingRemote? {
    let repository = repository
    var name: String?
    if let refusal = error as? GitNetworkRefusal {
      name = refusal.missingRemotes.first
    } else if MissingRemote.says(Self.text(of: error)) {
      let names = (try? await repository.remotes()) ?? []
      let message = Self.text(of: error).lowercased()
      for candidate in names {
        guard let url = try? await repository.remoteURL(candidate) else { continue }
        let bare = url.lowercased().replacingOccurrences(of: ".git", with: "")
        if message.contains(bare) || HostedRepository(url: url).map({ message.contains("\($0.owner)/\($0.name)".lowercased()) }) == true {
          name = candidate
          break
        }
      }
      if name == nil {
        if let branch = try? await repository.status().branch, let remote = try? await repository.pushRemote(for: branch) {
          name = remote
        } else if names.count == 1 {
          name = names[0]
        }
      }
    }
    guard let name, let url = try? await repository.remoteURL(name) else { return nil }
    return MissingRemote(name: name, url: url)
  }

  // MARK: History

  /// Drops the loaded history and loads the first page again.
  public func reloadHistory() async {
    historyGeneration += 1
    commits = []
    graph = []
    hasMoreCommits = true
    isLoadingCommits = false
    await loadMoreCommits()
  }

  /// Loads the history again, as far as it was loaded, and shows the commits it has until the new ones are there: a list
  /// that empties for a moment flashes.
  private func refreshHistory() async {
    guard !commits.isEmpty else { return await reloadHistory() }
    historyGeneration += 1
    let generation = historyGeneration
    // Nothing more is appended to the old list meanwhile.
    hasMoreCommits = false
    isLoadingCommits = false
    let limit = max(Self.pageSize, commits.count)
    do {
      let page = try await repository.log(logQuery, skip: 0, limit: limit)
      let layout = logQuery.showsGraph ? await Task.detached { CommitGraph.layout(page) }.value : []
      guard generation == historyGeneration else { return }
      commits = page
      graph = layout
      hasMoreCommits = page.count == limit && logQuery.searchField != .sha
    } catch {
      guard generation == historyGeneration else { return }
      commits = []
      graph = []
      report(error, title: String(localized: "Couldn't load history"))
    }
  }

  /// Loads the next page of history.
  public func loadMoreCommits() async {
    guard hasMoreCommits, !isLoadingCommits else { return }
    isLoadingCommits = true
    let generation = historyGeneration
    let skip = commits.count
    do {
      let page = try await repository.log(logQuery, skip: skip, limit: Self.pageSize)
      guard generation == historyGeneration else { return }
      commits += page
      let showsGraph = logQuery.showsGraph
      let all = commits
      let layout = showsGraph ? await Task.detached { CommitGraph.layout(all) }.value : []
      guard generation == historyGeneration else { return }
      graph = layout
      hasMoreCommits = page.count == Self.pageSize && logQuery.searchField != .sha
    } catch {
      guard generation == historyGeneration else { return }
      hasMoreCommits = false
      report(error, title: String(localized: "Couldn't load history"))
    }
    isLoadingCommits = false
  }

  // MARK: Actions

  /// Runs `work` as `activity`, reports a failure, and refreshes. Returns whether it succeeded.
  @discardableResult
  public func perform(
    _ activity: Activity, failureTitle: String,
    _ work: @Sendable @escaping (Repository) async throws -> Void
  ) async -> Bool {
    var repository = repository
    if activity.canCommit, let identity {
      guard let environment = await identity(activity) else { return false }
      if !environment.isEmpty { repository = repository.adding(environment: environment) }
    }
    self.activity = activity
    progress = nil
    defer {
      self.activity = nil
      progress = nil
    }
    var succeeded = true
    let isNetwork = Self.networkActivities.contains(activity)
    do {
      try await work(repository)
      if isNetwork { missingRemotes = [] }
    } catch let refusal as GitNetworkRefusal {
      succeeded = false
      let missing = await missingRemote(in: refusal)
      if let missing { remember(missing) }
      // Over HTTPS this time, if the user picks it: the same work, which reads `allowsHTTPS` from the task.
      var retry: (@MainActor @Sendable () async -> Void)?
      if refusal.offersHTTPS, !GitNetwork.allowsHTTPS {
        retry = { @MainActor [weak self] in
          await GitNetwork.$allowsHTTPS.withValue(true) {
            _ = await self?.perform(activity, failureTitle: failureTitle, work)
          }
        }
      }
      failure = Failure(
        title: failureTitle, message: refusal.message, refusal: refusal, retryOverHTTPS: retry, missingRemote: missing)
    } catch {
      succeeded = false
      if isNetwork, let missing = await missingRemote(in: error) {
        remember(missing)
        failure = Failure(title: failureTitle, message: Self.text(of: error), missingRemote: missing)
      } else {
        report(error, title: failureTitle)
      }
    }
    await refresh()
    return succeeded
  }

  private static let networkActivities: Set<Activity> = [.fetching, .pulling, .pushing]

  private static func text(of error: any Error) -> String {
    (error as? GitError)?.message ?? error.localizedDescription
  }

  private func remember(_ missing: MissingRemote) {
    missingRemotes.removeAll { $0.name == missing.name }
    missingRemotes.append(missing)
  }

  private func progressHandler() -> @Sendable (String) -> Void {
    { [weak self] line in Task { @MainActor in self?.progress = line } }
  }

  public func stage(_ changes: [FileChange]) async {
    let paths = changes.map(\.path)
    await perform(.staging, failureTitle: String(localized: "Couldn't stage")) { try await $0.stage(paths) }
  }

  public func unstage(_ changes: [FileChange]) async {
    let paths = changes.flatMap { [$0.originalPath, $0.path].compactMap { $0 } }
    await perform(.staging, failureTitle: String(localized: "Couldn't unstage")) { try await $0.unstage(paths) }
  }

  public func stageAll() async {
    await perform(.staging, failureTitle: String(localized: "Couldn't stage")) { try await $0.stageAll() }
  }

  public func unstageAll() async {
    await perform(.staging, failureTitle: String(localized: "Couldn't unstage")) { try await $0.unstageAll() }
  }

  public func discard(_ changes: [FileChange]) async {
    await perform(.discarding, failureTitle: String(localized: "Couldn't discard changes")) {
      try await $0.discard(changes)
    }
  }

  public func discardStaged(_ changes: [FileChange]) async {
    await perform(.discarding, failureTitle: String(localized: "Couldn't discard changes")) {
      try await $0.discardStaged(changes)
    }
  }

  public func ignore(_ pattern: String) async {
    await perform(.staging, failureTitle: String(localized: "Couldn't add to .gitignore")) { try await $0.ignore(pattern) }
  }

  public func stageLines(_ lines: Set<Int>, of diff: FileDiff) async {
    await perform(.staging, failureTitle: String(localized: "Couldn't stage lines")) {
      try await $0.stageLines(lines, of: diff)
    }
  }

  public func unstageLines(_ lines: Set<Int>, of diff: FileDiff) async {
    await perform(.staging, failureTitle: String(localized: "Couldn't unstage lines")) {
      try await $0.unstageLines(lines, of: diff)
    }
  }

  public func discardLines(_ lines: Set<Int>, of diff: FileDiff) async {
    await perform(.discarding, failureTitle: String(localized: "Couldn't discard lines")) {
      try await $0.discardLines(lines, of: diff)
    }
  }

  @discardableResult
  public func commit(message: String, amend: Bool = false) async -> Bool {
    await perform(.committing, failureTitle: String(localized: "Couldn't commit")) {
      try await $0.commit(message: message, amend: amend)
    }
  }

  @discardableResult
  public func fetch() async -> Bool {
    let progress = progressHandler()
    return await perform(.fetching, failureTitle: String(localized: "Couldn't fetch")) {
      try await $0.fetch(progress: progress)
    }
  }

  @discardableResult
  public func pull() async -> Bool {
    let progress = progressHandler()
    return await perform(.pulling, failureTitle: String(localized: "Couldn't pull")) {
      try await $0.pull(progress: progress)
    }
  }

  @discardableResult
  public func push(force: Bool = false) async -> Bool {
    let progress = progressHandler()
    return await perform(.pushing, failureTitle: String(localized: "Couldn't push")) {
      try await $0.push(force: force, progress: progress)
    }
  }

  /// Pushes `tag` to the push remote, without moving a tag already there.
  @discardableResult
  public func pushTag(_ tag: Tag) async -> Bool {
    let progress = progressHandler()
    let name = tag.name
    return await perform(.pushing, failureTitle: String(localized: "Couldn't push \(name)")) {
      try await $0.pushTag(name, progress: progress)
    }
  }

  /// Adds `url` as remote `name` and pushes the current branch to it, tracking it. The remote
  /// stays when the push fails, so the next push retries it.
  @discardableResult
  public func publish(to url: String, remote name: String = "origin") async -> Bool {
    let progress = progressHandler()
    return await perform(.pushing, failureTitle: String(localized: "Couldn't publish")) {
      try await $0.addRemote(name, url: url)
      try await $0.push(progress: progress)
    }
  }

  public func switchTo(_ branch: Branch) async {
    await perform(.switchingBranch, failureTitle: String(localized: "Couldn't switch to \(branch.name)")) {
      try await $0.switchTo(branch)
    }
  }

  @discardableResult
  public func createBranch(_ name: String, from startPoint: String? = nil, checkout: Bool = true)
    async -> Bool
  {
    await perform(.switchingBranch, failureTitle: String(localized: "Couldn't create \(name)")) {
      try await $0.createBranch(name, from: startPoint, checkout: checkout)
    }
  }

  public func deleteBranch(_ branch: Branch, force: Bool = false) async {
    await perform(.switchingBranch, failureTitle: String(localized: "Couldn't delete \(branch.name)")) {
      try await $0.deleteBranch(branch.name, force: force)
    }
  }

  public func deleteBranch(_ branch: Branch, andUpstream upstream: Branch) async {
    let progress = progressHandler()
    deletingBranches.insert(branch.id)
    defer { deletingBranches.remove(branch.id) }
    await perform(.deletingBranch, failureTitle: String(localized: "Couldn't delete \(branch.name)")) {
      try await $0.deleteRemoteBranch(upstream, progress: progress)
      try await $0.deleteBranch(branch.name, force: true)
    }
  }

  public func stash(message: String? = nil, includeUntracked: Bool = true) async {
    await perform(.stashing, failureTitle: String(localized: "Couldn't stash")) {
      try await $0.stash(message: message, includeUntracked: includeUntracked)
    }
  }

  public func applyStash(_ stash: Stash) async {
    await perform(.stashing, failureTitle: String(localized: "Couldn't apply the stash")) {
      try await $0.applyStash(stash)
    }
  }

  public func popStash(_ stash: Stash) async {
    await perform(.stashing, failureTitle: String(localized: "Couldn't pop the stash")) {
      try await $0.popStash(stash)
    }
  }

  public func dropStash(_ stash: Stash) async {
    await perform(.stashing, failureTitle: String(localized: "Couldn't drop the stash")) {
      try await $0.dropStash(stash)
    }
  }

  public func merge(_ branch: Branch) async {
    await perform(.merging, failureTitle: String(localized: "Couldn't merge \(branch.name)")) {
      try await $0.merge(branch)
    }
  }

  public func revert(_ commit: Commit) async {
    await perform(.reverting, failureTitle: String(localized: "Couldn't revert \(commit.shortID)")) {
      try await $0.revert(commit)
    }
  }

  public func checkout(_ commit: Commit) async {
    await perform(.checkingOut, failureTitle: String(localized: "Couldn't check out \(commit.shortID)")) {
      try await $0.checkout(commit)
    }
  }

  public func cherryPick(_ commit: Commit) async {
    await perform(.cherryPicking, failureTitle: String(localized: "Couldn't cherry-pick \(commit.shortID)")) {
      try await $0.cherryPick(commit)
    }
  }

  public func reset(to commit: Commit, mode: Repository.ResetMode = .mixed) async {
    await perform(.resetting, failureTitle: String(localized: "Couldn't reset to \(commit.shortID)")) {
      try await $0.reset(to: commit.id, mode: mode)
    }
  }

  /// Undoes the last commit, keeping its changes staged. Returns its message, or `nil` on failure.
  public func undoLastCommit() async -> String? {
    let box = StringBox()
    let succeeded = await perform(.resetting, failureTitle: String(localized: "Couldn't undo the commit")) {
      box.value = try await $0.undoLastCommit()
    }
    return succeeded ? box.value : nil
  }

  /// The loaded commits with `ids`, newest first, when they can be squashed into one; otherwise
  /// throws a `GitError` that says why. `Repository.squash` checks again against the repository.
  public func squashRun(_ ids: Set<Commit.ID>) throws -> [Commit] {
    let selected = commits.filter { ids.contains($0.id) }
    guard selected.count == ids.count else {
      throw GitError(message: "Some of these commits are no longer in the history.")
    }
    let run = try Commit.squashRun(selected)
    guard isOnHead(run[0].id) else { throw GitError.squashOffHead }
    return run
  }

  /// Whether `id` is HEAD or one of its ancestors, as far as the loaded history shows.
  private func isOnHead(_ id: Commit.ID) -> Bool {
    guard let head = status?.headOID else { return false }
    // The current branch's history is all on HEAD, and a search can't be followed through.
    if (!logQuery.allBranches && logQuery.revision == nil) || !logQuery.showsGraph { return true }
    let byID = Dictionary(commits.map { ($0.id, $0) }) { first, _ in first }
    var stack = [head]
    var seen = Set<String>()
    while let next = stack.popLast() {
      if next == id { return true }
      guard seen.insert(next).inserted, let commit = byID[next] else { continue }
      stack += commit.parents
    }
    return false
  }

  /// Squashes `commits` into one with `message`. Returns the new commit, or `nil` on failure.
  public func squash(_ commits: [Commit], message: String) async -> String? {
    let box = StringBox()
    let succeeded = await perform(.squashing, failureTitle: String(localized: "Couldn't squash the commits")) {
      box.value = try await $0.squash(commits, message: message)
    }
    return succeeded ? box.value : nil
  }

  @discardableResult
  public func createTag(_ name: String, at commit: Commit?, message: String? = nil) async -> Bool {
    await perform(.tagging, failureTitle: String(localized: "Couldn't create tag \(name)")) {
      try await $0.createTag(name, at: commit?.id, message: message)
    }
  }

  /// Whether `commit` is on HEAD but not pushed yet.
  public func isUnpushed(_ commit: Commit) -> Bool { unpushed.contains(commit.id) }

  public func continueOperation() async {
    guard let operation = status?.operation else { return }
    await perform(.continuing, failureTitle: String(localized: "Couldn't continue")) {
      try await $0.continueOperation(operation)
    }
  }

  public func abortOperation() async {
    guard let operation = status?.operation else { return }
    await perform(.aborting, failureTitle: String(localized: "Couldn't abort")) {
      try await $0.abortOperation(operation)
    }
  }

  // MARK: Conflicts

  /// Writes the resolved text of a conflicted file and marks it resolved.
  @discardableResult
  public func resolveConflict(_ change: FileChange, with text: String) async -> Bool {
    let path = change.path
    return await perform(.resolving, failureTitle: String(localized: "Couldn't resolve \(change.fileName)")) {
      try await $0.resolveConflict(path, with: text)
    }
  }

  /// Resolves a conflicted file with one side's whole version (deleting it if that side did).
  @discardableResult
  public func resolveConflict(_ change: FileChange, taking side: ConflictSide) async -> Bool {
    let path = change.path
    return await perform(.resolving, failureTitle: String(localized: "Couldn't resolve \(change.fileName)")) {
      try await $0.resolveConflict(path, taking: side)
    }
  }

  // MARK: Errors

  public func report(_ error: any Error, title: String) {
    if error is CancellationError { return }
    let message = (error as? GitError)?.message ?? error.localizedDescription
    failure = Failure(title: title, message: message)
  }
}

private final class StringBox: @unchecked Sendable {
  var value: String?
}
