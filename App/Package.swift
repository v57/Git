// swift-tools-version: 6.4

import PackageDescription

/// Another v57 repository: GitHub's main branch, or the checkout next to this repository with `V57_LOCAL=1` (in
/// Xcode, open Git-Local.xcworkspace instead).
func v57(_ name: String) -> Package.Dependency {
  Context.environment["V57_LOCAL"] == nil
    ? .package(url: "https://github.com/v57/\(name).git", branch: "main") : .package(path: "../../\(name)")
}

/// This repository's libraries, the package at "..": SwiftPM names a path dependency after its folder, which is Git in
/// the main checkout and the worktree's own name in a worktree.
let kits = String(Context.packageDirectory.split(whereSeparator: { $0 == "/" || $0 == "\\" }).dropLast().last ?? "Git")

/// The apps, a package of their own so the libraries (the package one folder up, which Markdown and Dev depend on)
/// carry none of the apps' dependencies:
///
/// - GitEntry: the app for the platform being built, GitApp or GitMobileApp, which is all the entry point
///   (Sources/Git/GitMain.swift) links. Git.xcodeproj builds that file into Git.app with Resources (the icon, assets
///   and entitlements); on Linux and Windows the Git target below does.
/// - GitApp: the Mac app, and the app on Linux and Windows.
/// - GitMobileApp: the iPhone and iPad app, and the app on Android, which has no git command either.
/// - GitUI: what both apps show: the diff's hunk cards and highlighting, the change kind badge, the message sheet and
///   the GitHub settings (the sign-in sheet is the libraries' GitHubUI, which Markdown shows too).
/// - GitRemote: repositories on the user's other devices, for both apps: the vault's projects there, the SSH login
///   (this device's key or a saved password) and GitKit's transport over one SSH connection (SSHGitTransport). Also
///   the security level, and on Apple platforms GitEngine doing network actions in the app with this device's key.
let appSettings: [SwiftSetting] = [
  .swiftLanguageMode(.v5), .defaultIsolation(MainActor.self), .enableUpcomingFeature("ApproachableConcurrency"),
  .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
  name: "GitApp", platforms: [.macOS(.v15), .iOS(.v17)],
  products: [
    .library(name: "GitEntry", targets: ["GitEntry"]),
    .library(name: "GitApp", targets: ["GitApp"]),
    .library(name: "GitMobileApp", targets: ["GitMobileApp"]),
  ],
  dependencies: [
    // This repository's libraries.
    .package(path: ".."),
    // CodeHighlighting for the diffs and CodeWorkspace's ProjectIcon for the projects' icons; the shared design, the
    // user's vault (repositories, devices, accounts), in-app updates and SSH to the user's Macs.
    v57("Code"), v57("Component"), v57("Vault"), v57("UpdateKit"), v57("SSH"),
  ],
  targets: [
    .target(
      name: "GitEntry",
      dependencies: [
        .target(name: "GitApp", condition: .when(platforms: [.macOS, .linux, .windows])),
        .target(name: "GitMobileApp", condition: .when(platforms: [.iOS, .android])),
      ],
      swiftSettings: appSettings),
    .target(
      name: "GitUI",
      dependencies: [
        "GitRemote", .product(name: "GitKit", package: kits), .product(name: "GitHubKit", package: kits),
        .product(name: "GitHubUI", package: kits), .product(name: "CodeHighlighting", package: "Code"),
        .product(name: "ComponentKit", package: "Component"), .product(name: "VaultKit", package: "Vault"),
        .product(name: "VaultUI", package: "Vault"),
      ],
      swiftSettings: appSettings),
    .target(
      name: "GitRemote",
      dependencies: [
        .product(name: "GitKit", package: kits), .product(name: "VaultKit", package: "Vault"),
        .product(name: "VaultUI", package: "Vault"), .product(name: "SSHKit", package: "SSH"),
        // Git in Swift, for network actions in the app. Elsewhere they stay with the git command.
        .product(name: "GitEngine", package: kits, condition: .when(platforms: [.macOS, .iOS, .android])),
      ],
      swiftSettings: appSettings),
    .target(
      name: "GitApp",
      dependencies: [
        "GitUI", "GitRemote", .product(name: "GitKit", package: kits), .product(name: "GitHubKit", package: kits),
        .product(name: "GitHubUI", package: kits), .product(name: "CodeHighlighting", package: "Code"),
        .product(name: "CodeWorkspace", package: "Code"),
        .product(name: "UpdateKit", package: "UpdateKit", condition: .when(platforms: [.macOS, .linux, .windows])),
        .product(name: "VaultKit", package: "Vault"), .product(name: "VaultUI", package: "Vault"),
        .product(name: "ComponentKit", package: "Component"),
      ],
      swiftSettings: appSettings),
    .target(
      name: "GitMobileApp",
      dependencies: [
        "GitUI", "GitRemote", .product(name: "GitKit", package: kits), .product(name: "GitEngine", package: kits),
        .product(name: "GitHubKit", package: kits), .product(name: "CodeHighlighting", package: "Code"),
        .product(name: "VaultKit", package: "Vault"), .product(name: "VaultUI", package: "Vault"),
        .product(name: "ComponentKit", package: "Component"), .product(name: "SSHKit", package: "SSH"),
      ],
      swiftSettings: appSettings),
  ])

// Dev's screenshot scenes (`.dev/screenshots.json`).
package.dependencies += [v57("Dev")]
for target in package.targets where target.name == "GitApp" {
  target.dependencies += [.product(name: "DevScreenshots", package: "Dev")]
}

#if os(Windows) || os(Linux) || V57_ANDROID
// Off Apple platforms SwiftUI, SwiftData and SQLite3 are v57/SwiftUI's, and SwiftUIPortability adds the Foundation
// APIs swift-corelibs-foundation lacks. Only here: on Apple platforms the apps use Apple's frameworks, and
// v57/SwiftUI (with its swift-syntax) stays out of the package graph Xcode resolves.
package.dependencies += [v57("SwiftUI")]
// On Apple platforms `import Foundation` brings Combine (ObservableObject, @Published), URLSession and the file APIs
// SwiftUIPortability adds along: every file gets them here too.
#if V57_ANDROID
// … and `import SwiftUI` brings Observation.
let offAppleModules = ["Combine", "FoundationNetworking", "Observation", "SwiftUIPortability"]
#else
let offAppleModules = ["Combine", "FoundationNetworking", "SwiftUIPortability"]
#endif
let offAppleSettings =
  appSettings + [
    .unsafeFlags(
      offAppleModules.flatMap {
        ["-Xfrontend", "-import-module", "-Xfrontend", $0]
      })
  ]
for target in package.targets where ["GitEntry", "GitUI", "GitRemote", "GitApp", "GitMobileApp"].contains(target.name) {
  target.dependencies += [
    .product(name: "SwiftUI", package: "SwiftUI"), .product(name: "SwiftUIPortability", package: "SwiftUI"),
  ]
  if target.name == "GitApp" {
    target.dependencies += [
      .product(name: "SwiftData", package: "SwiftUI"), .product(name: "SQLite3", package: "SwiftUI"),
    ]
  }
  // The host key fingerprints (SHA256).
  if ["GitRemote", "GitMobileApp"].contains(target.name) { target.dependencies += [.product(name: "CryptoKit", package: "SwiftUI")] }
  target.swiftSettings = offAppleSettings
}
// The entry point, Sources/Git/GitMain.swift, which the Xcode project builds on Apple platforms.
#if os(Windows)
// The app: a DLL the SwiftUI WinUI host loads (SwiftUI's Windows/scripts/build-app.ps1 -PackagePath <this folder>
// -Product GitWinUI).
package.targets.append(
  .target(
    name: "Git", dependencies: ["GitEntry", .product(name: "SwiftUI", package: "SwiftUI")],
    swiftSettings: offAppleSettings))
package.products.append(.library(name: "GitWinUI", type: .dynamic, targets: ["Git"]))
#elseif os(Linux)
// The app on SwiftUI's GTK backend (in App/: V57_LOCAL=1 swift build --product Git; SwiftUI's Linux/scripts/build-app
// stages it).
package.targets.append(
  .executableTarget(
    name: "Git", dependencies: ["GitEntry", .product(name: "SwiftUI", package: "SwiftUI")],
    swiftSettings: offAppleSettings))
package.products.append(.executable(name: "Git", targets: ["Git"]))
#elseif V57_ANDROID
// On Android the app is a shared library the Kotlin host loads (SwiftUI's Android/scripts/build-app --package-path
// <this folder> --product GitAndroid).
package.targets.append(
  .target(
    name: "Git", dependencies: ["GitEntry", .product(name: "SwiftUI", package: "SwiftUI")],
    swiftSettings: offAppleSettings))
package.products.append(.library(name: "GitAndroid", type: .dynamic, targets: ["Git"]))
#endif
#endif
