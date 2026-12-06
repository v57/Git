import ComponentKit
import GitHubKit
import GitHubUI
import GitKit
import GitUI
import SwiftUI

/// Publishes a repository that has no remote: creates it on GitHub (private or public, for the
/// user or one of their organizations), adds it as `origin` and pushes the current branch.
///
/// For a remote GitHub said it doesn't have (`RepositorySession.unpublishedGitHubRemote`: an `origin` set before the
/// repository was made there), it creates that one, with the owner and name its address gives, and pushes to it.
struct PublishRepositorySheet: View {
  let session: RepositorySession
  /// The remote to create on GitHub, read when the sheet opens; nil to add `origin`.
  private let existing: MissingRemote?
  @Environment(GitHubAccount.self) private var account
  @Environment(\.kitDismiss) private var dismiss
  @State private var name: String
  @State private var description = ""
  /// The organization that will own it, or `nil` for the signed-in user.
  @State private var organization: String?
  @State private var isPrivate = true
  @State private var creating: Task<Void, Never>?
  @State private var error: String?
  @State private var signInRequest: GitHubSignInRequest?

  init(session: RepositorySession) {
    self.session = session
    existing = session.unpublishedGitHubRemote
    _name = State(initialValue: existing?.gitHub?.name ?? NewRepository.normalizedName(session.repository.name))
  }

  private var owner: String { existing?.gitHub?.owner ?? organization ?? account.user?.login ?? "" }
  /// The address's owner, when it isn't the signed-in user: an organization, created under `/orgs`.
  private var existingOrganization: String? {
    guard let owner = existing?.gitHub?.owner else { return nil }
    return owner.caseInsensitiveCompare(account.user?.login ?? "") == .orderedSame ? nil : owner
  }
  private var repositoryName: String { existing?.gitHub?.name ?? NewRepository.normalizedName(name) }
  private var branch: String { session.status?.branch ?? "the current branch" }

  /// A private repository needs the `repo` scope; `public_repo` can only create public ones.
  private var needsPrivateAccess: Bool {
    isPrivate && account.permissions.repositories != .all
  }

  private var canPublish: Bool {
    account.isSignedIn && !repositoryName.isEmpty && creating == nil && !needsPrivateAccess
      && session.status?.branch != nil && session.headCommit != nil && (existing == nil || account.user != nil)
  }

  private var meta: String {
    if let existing {
      return String(localized: "Creates github.com/\(owner)/\(repositoryName), where \(existing.name) points, and pushes \(branch) to it.")
    }
    return String(localized: "Creates github.com/\(owner)/\(repositoryName) and pushes \(branch) to it as origin.")
  }

  var body: some View {
    KitSheet(
      title: "Publish to GitHub", meta: meta,
      systemImage: "icloud.and.arrow.up", status: creating == nil ? .idle : .working, width: 480
    ) {
      if account.isSignedIn {
        FormCard(footer: footerText) {
          if let existing {
            // The remote's address names both: the repository goes where it points.
            FormRow(
              "Repository", help: "From \(existing.name)’s address", systemImage: "folder", hue: .indigo
            ) {
              Text(verbatim: "\(owner)/\(repositoryName)").foregroundStyle(.kitSecondary)
            }
          } else {
            FormRow("Owner", systemImage: "person", hue: .indigo) {
              KitPicker(
                "Owner", selection: $organization,
                segments: [KitSegment(account.user?.login ?? "", value: String?.none, systemImage: "person")]
                  + account.organizations.map {
                    KitSegment($0.login, value: Optional($0.login), systemImage: "building.2")
                  })
            }
            if !account.permissions.organizations {
              GrantHint(text: "Only organizations where your membership is public are listed.") {
                grant(.organizations)
              }
            }
            FormRow("Name", systemImage: "character.cursor.ibeam", field: TextField("Name", text: $name))
          }
          FormRow(
            "Description", help: "Optional", systemImage: "text.alignleft",
            field: TextField("Description", text: $description))
          FormRow("Visibility", help: visibilityText, systemImage: isPrivate ? "lock" : "globe", hue: .teal) {
            KitSegmented(selection: $isPrivate, options: [("Private", true), ("Public", false)])
          }
          if needsPrivateAccess {
            GrantHint(text: "Git can only create public repositories with your current permissions.") {
              grant(.privateRepositories)
            }
          }
        }
        .disabled(creating != nil)
      } else {
        FormCard {
          FormRow("Sign in to GitHub", help: "To create a repository for this one.", systemImage: "person.crop.circle") {
            Button("Sign In…") { signInRequest = GitHubSignInRequest(permissions: .recommended) }.buttonStyle(.kit)
          }
        }
      }
      if let error {
        Banner("Couldn’t publish", message: "\(error)", systemImage: "exclamationmark.triangle", hue: .red)
      }
    } footer: {
      if creating != nil {
        SheetStatus("Creating \(owner)/\(repositoryName)…", systemImage: "icloud.and.arrow.up", status: .working)
      }
      Spacer(minLength: 0)
      Button("Cancel") {
        creating?.cancel()
        dismiss()
      }
      .keyboardShortcut(.cancelAction)
      Button("Publish", action: publish)
        .buttonStyle(.kitPrimary)
        .keyboardShortcut(.defaultAction)
        .disabled(!canPublish)
    }
    .animation(.kit, value: account.isSignedIn)
    .animation(.kit, value: needsPrivateAccess)
    .kitSheet(item: $signInRequest) { GitHubSignInSheet(account: account, permissions: $0.permissions) }
    // Picks up organizations joined since sign-in.
    .task(id: account.isSignedIn) { await account.refresh() }
    .onAppear {
      if account.permissions.repositories == .publicOnly { isPrivate = false }
    }
  }

  private func grant(_ permission: GitHubPermission) {
    signInRequest = GitHubSignInRequest(permissions: account.permissions.union(permission.permissions))
  }

  /// What else publishing does, under the form.
  private var footerText: String? {
    var lines: [String] = []
    if account.isSignedIn && account.permissions.repositories != .all {
      lines.append(String(localized: "Pushing uses your own git credentials, since Git’s access is limited to public repositories."))
    }
    if session.headCommit == nil { lines.append(String(localized: "Commit something first: there is nothing to push yet.")) }
    return lines.isEmpty ? nil : lines.joined(separator: " ")
  }

  private var visibilityText: LocalizedStringKey {
    switch (isPrivate, organization) {
    case (true, nil): "Only you and people you invite can see it."
    case (true, let organization?): "Only members of \(organization) with access can see it."
    case (false, _): "Anyone on the internet can see it. You choose who can commit."
    }
  }

  private func publish() {
    guard canPublish, let api = account.api else { return }
    let repository = NewRepository(
      name: repositoryName,
      description: description.trimmingCharacters(in: .whitespacesAndNewlines),
      isPrivate: isPrivate, organization: existing == nil ? organization : existingOrganization)
    let session = session
    let owner = owner
    let existing = existing
    error = nil
    creating = Task {
      defer { creating = nil }
      do {
        // An empty repository of the same name (one a cancelled publish created) becomes the remote.
        let created = try await api.createOrAdoptRepository(repository, owner: owner)
        dismiss()
        // Pushing shows in the toolbar; a failure shows in the window's alert, and the remote
        // stays so Push retries it.
        if existing != nil {
          Task { await session.push() }
        } else {
          Task { await session.publish(to: created.cloneURL.absoluteString) }
        }
      } catch {
        guard !Task.isCancelled else { return }
        if case GitHubError.unauthorized = error { account.signOut() }
        self.error = error.localizedDescription
      }
    }
  }
}

/// A missing permission's explanation with Grant…, under the control that needs it.
private struct GrantHint: View {
  let text: LocalizedStringKey
  let grant: () -> Void

  var body: some View {
    FormRow("Needs a permission", help: text, systemImage: "key", hue: .orange) {
      Button("Grant…", action: grant).buttonStyle(.kit)
    }
  }
}

extension RepositorySession {
  /// A remote GitHub said it doesn't have, which Publish creates: the one the current branch tracks, else `origin`,
  /// else the first.
  var unpublishedGitHubRemote: MissingRemote? {
    let gitHub = missingRemotes.filter { $0.gitHub != nil }
    let tracked = status?.upstream?.split(separator: "/").first.map(String.init)
    return gitHub.first { $0.name == tracked } ?? gitHub.first { $0.name == "origin" } ?? gitHub.first
  }
}
