import ComponentKit
import GitKit
import GitRemote
import GitUI
import SwiftUI

/// The selected commit, as in the design's inspector: the message with the refs, the author and
/// sha, the changed files with their line counts, the actions, and the selected file's hunks.
struct CommitInspector: View {
  let session: RepositorySession
  @Bindable var state: RepositoryViewState

  var body: some View {
    Group {
      if let id = state.selectedCommit, let commit = session.commits.first(where: { $0.id == id }) {
        CommitDetail(session: session, commit: commit, state: state)
          .id(commit.id)
          .transition(.detail)
      } else {
        // Late: the history that just opened picks its first commit once it has loaded.
        EmptyState(systemImage: "clock", title: "No Commit Selected", message: "Pick a commit to see what it changed.")
          .kitAppearDelay()
          .kitPane(.secondary)
          .transition(.opacity)
      }
    }
    .animation(.kit, value: state.selectedCommit)
    .frame(maxHeight: .infinity)
  }
}

private struct CommitDetail: View {
  let session: RepositorySession
  let commit: Commit
  @Bindable var state: RepositoryViewState
  @Environment(\.colorScheme) private var colorScheme
  @State private var files: [CommitFile]?
  @State private var loaded: LoadedDiff?
  @State private var selection: Set<Int> = []
  @State private var confirmCheckout = false
  @State private var confirmRevert = false
  @State private var branchStart: Commit?
  @State private var tagTarget: Commit?
  @State private var showsFullDiff = false
  @State private var showsMore = false

  private var selectedFile: CommitFile? {
    files?.first { $0.id == state.selectedCommitFile } ?? files?.first
  }

  var body: some View {
    KitInspector(width: nil) {
      InspectorHeader(commit.subject, meta: headerMeta, systemImage: "smallcircle.filled.circle", hue: .blue) {
        ForEach(RefChip.Ref.arranged(commit.refs.map(RefChip.Ref.init))) { ref in
          RefChip(ref, maxWidth: nil).controlSize(.small)
        }
      }
      author
      fileList
      ActionBar {
        Button("Check Out") { confirmCheckout = true }
          .disabled(session.isBusy || commit.id == session.status?.headOID)
        Button("Revert…") { confirmRevert = true }
          .disabled(session.isBusy)
        Button("Cherry-Pick") { Task { await session.cherryPick(commit) } }
          .disabled(session.isBusy || commit.id == session.status?.headOID)
        Button("More Actions", systemImage: "ellipsis") { showsMore.toggle() }
          .labelStyle(.iconOnly)
          .kitMenu(isPresented: $showsMore) {
            CommitCreateItems(session: session, commit: commit, branchStart: $branchStart, tagTarget: $tagTarget)
          }
      }
      diffPreview
    }
    .task { await loadFiles() }
    .task(id: DiffKey(file: selectedFile, dark: colorScheme == .dark)) { await loadDiff() }
    .kitConfirmation(
      "Check out \(commit.shortID)?", isPresented: $confirmCheckout,
      message: "You'll be on this commit without a branch. Create a branch to keep work you do here.",
      systemImage: "arrow.uturn.backward", confirm: "Check Out", role: nil
    ) {
      Task { await session.checkout(commit) }
    }
    .kitConfirmation(
      "Revert \(commit.shortID)?", isPresented: $confirmRevert,
      message: "A new commit undoes the changes of “\(commit.subject)”.",
      systemImage: "arrow.uturn.backward", confirm: "Revert", role: nil
    ) {
      Task { await session.revert(commit) }
    }
    .kitSheet(item: $branchStart) { commit in NewBranchSheet(session: session, startPoint: commit.id) }
    .kitSheet(item: $tagTarget) { commit in NewTagSheet(session: session, commit: commit) }
    .kitSheet(isPresented: $showsFullDiff) { fullDiff }
  }

  private var headerMeta: [String] {
    let count = files?.count
    return [commit.shortID, count.map { String(localized: "\($0) files changed") } ?? ""]
  }

  // MARK: Author

  private var author: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        Avatar(name: commit.authorName, size: 32)
        VStack(alignment: .leading, spacing: 1) {
          Text(commit.authorName).kitFont(.headline)
          Text(commit.authorDate.kitFormatted(.dayAndTime)).kitFont(.caption)
        }
        .help("\(commit.authorName) <\(commit.authorEmail)>")
        Spacer()
        Button(commit.shortID, systemImage: "doc.on.doc") { KitPasteboard.copy(commit.id) }
          .buttonStyle(.kitPlain)
          .monospaced()
          .help("Copy \(commit.id)")
          .accessibilityLabel("Copy commit hash")
      }
      if !commit.body.isEmpty {
        ScrollView {
          Text(commit.body)
            .foregroundStyle(.kitSecondary)
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .frame(maxHeight: 110)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(10)
    .kitSurface(.card)
  }

  // MARK: Files

  private var fileList: some View {
    let files = files ?? []
    let added = files.compactMap(\.lines?.added).reduce(0, +)
    let removed = files.compactMap(\.lines?.removed).reduce(0, +)
    return KitSection(
      Text("Files"),
      content: {
        ForEach(files) { file in
          FileRow(file: file, repository: session.repository, isSelected: file.id == selectedFile?.id) {
            state.selectedCommitFile = file.id
          }
        }
      },
      icon: {
        LiveIcon(systemImage: "doc.text", hue: .green, status: self.files == nil ? .working : .idle)
      },
      meta: {
        HStack(spacing: 6) {
          Text("\(files.count) changed")
          if !files.isEmpty { Diffstat(added: added, removed: removed) }
        }
      },
      accessory: { EmptyView() })
  }

  // MARK: Diff

  private var diffPreview: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(selectedFile?.path ?? "")
          .kitFont(.mono)
          .lineLimit(1)
          .truncationMode(.head)
        Spacer()
        Button("Open Diff") { showsFullDiff = true }
          .buttonStyle(.kitPlain)
          .disabled(loaded == nil)
      }
      .padding(.horizontal, 6)
      Group {
        if let loaded, loaded.target.path == selectedFile?.path {
          Group {
            if loaded.diff.hunks.isEmpty {
              DiffPlaceholder(diff: loaded.diff)
            } else {
              HunkCards(content: loaded, selection: $selection)
            }
          }
          .id(loaded.target)
          .transition(.opacity)
        } else if files?.isEmpty == true {
          EmptyState(systemImage: "equal", title: "No Changes")
        } else {
          LiveIcon(systemImage: "doc.text", hue: .gray, status: .working, size: 24)
            .frame(maxWidth: .infinity, minHeight: 120)
        }
      }
      .animation(.kit, value: loaded?.target)
    }
  }

  private var fullDiff: some View {
    KitSheet(
      title: loaded?.diff.path ?? "", meta: loaded.map { "+\($0.diff.additions) −\($0.diff.deletions)" },
      systemImage: "doc.text", width: 900, onClose: { showsFullDiff = false }
    ) {
      if let loaded {
        ScrollView { HunkCards(content: loaded, selection: $selection) }
          .frame(minHeight: 560)
      }
    }
  }

  private struct DiffKey: Hashable {
    var file: CommitFile?
    var dark: Bool
  }

  private func loadFiles() async {
    do {
      let files = try await session.repository.changedFiles(in: commit)
      self.files = files
      if !files.contains(where: { $0.id == state.selectedCommitFile }) {
        state.selectedCommitFile = files.first?.id
      }
    } catch {
      files = []
      session.report(error, title: String(localized: "Couldn't load the commit"))
    }
  }

  private func loadDiff() async {
    selection = []
    guard let file = selectedFile else {
      loaded = nil
      return
    }
    let target = DiffTarget.commit(
      sha: commit.id, parent: commit.parents.first, path: file.path,
      originalPath: file.originalPath)
    do {
      let result = try await LoadedDiff.load(
        target, repository: session.repository, isDark: colorScheme == .dark)
      guard !Task.isCancelled else { return }
      loaded = result
    } catch {
      guard !Task.isCancelled else { return }
      session.report(error, title: String(localized: "Couldn't load the diff"))
    }
  }
}

/// A commit menu's Branch from Here…, Tag…, Push Tag for its tags, Copy SHA and Copy Message (History's context
/// menu, the inspector's “…”).
struct CommitCreateItems: View {
  let session: RepositorySession
  let commit: Commit
  @Binding var branchStart: Commit?
  @Binding var tagTarget: Commit?

  var body: some View {
    Button("Branch from Here…", systemImage: "arrow.triangle.branch") { branchStart = commit }
      .kitMenuPreview("Starts a new branch at \(commit.shortID). You name it first.")
    Button("Tag…", systemImage: "tag") { tagTarget = commit }
      .kitMenuPreview("Tags \(commit.shortID). You name the tag first.")
    ForEach(session.tags.filter { $0.commit == commit.id }) { tag in
      PushTagButton(session: session, tag: tag, namesTag: true)
    }
    Divider()
    Button("Copy SHA", systemImage: "doc.on.doc") { KitPasteboard.copy(commit.id) }
      .kitMenuHint(commit.shortID)
    Button("Copy Message", systemImage: "text.quote") { KitPasteboard.copy(commit.message) }
  }
}

/// Push Tag: sends a tag to the push remote, never moving one already there (the sidebar's tag menu, a commit's).
struct PushTagButton: View {
  let session: RepositorySession
  let tag: Tag
  /// “Push Tag v1.0” where the menu isn't the tag's own.
  var namesTag = false

  /// Where it goes, when that's plain: the only remote, or origin, which a branch without its own push remote uses.
  private var remote: String? {
    if session.remotes.count == 1 { return session.remotes[0] }
    return session.remotes.contains("origin") ? "origin" : nil
  }

  var body: some View {
    Button(title, systemImage: "arrow.up.circle") {
      Task { await session.pushTag(tag) }
    }
    .kitMenuPreview(preview)
    .disabled(session.isBusy || session.remotes.isEmpty || GitSecurity.refusal(for: session.repository) != nil)
  }

  private var title: LocalizedStringKey { namesTag ? "Push Tag \(tag.name)" : "Push Tag" }

  private var preview: LocalizedStringKey {
    if session.remotes.isEmpty { return "This repository has no remote to push \(tag.name) to." }
    if let remote {
      return "Sends \(tag.name) to \(remote), with the commits it needs. A tag \(remote) already has is never moved."
    }
    return "Sends \(tag.name) to the branch's push remote, with the commits it needs. A tag already there is never moved."
  }
}

/// A changed file in the inspector: its change's tile, name and folder, and its line counts. The selected one is
/// raised, as the sidebar's current row; its context menu opens the file as it is in the working tree.
private struct FileRow: View {
  let file: CommitFile
  let repository: Repository
  let isSelected: Bool
  let select: () -> Void

  var body: some View {
    SidebarRow(file.fileName) {
      ChangeKindBadge(kind: file.kind)
    } trailing: {
      if let lines = file.lines {
        Diffstat(added: lines.added, removed: lines.removed)
      } else {
        Text("binary")
      }
    }
    .title(Text(file.fileName) + Text("  \(file.directory)").foregroundStyle(.kitSecondary).font(KitFont.caption.font))
    .isCurrent(isSelected)
    .action(select)
    .animation(.kit, value: isSelected)
    .help(file.originalPath.map { "\($0) → \(file.path)" } ?? file.path)
    .kitContextMenu { FileOpenItems(repository: repository, path: file.path, inCommit: true) }
  }
}
