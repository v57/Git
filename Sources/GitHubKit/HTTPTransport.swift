import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Sends HTTP requests; `URLSession` in the app, a fake in tests.
public protocol HTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension URLSession: HTTPTransport {
  public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    #if DEBUG
      let request = GitHubStandIn.redirect(request)
    #endif
    let (data, response) = try await data(for: request)
    guard let http = response as? HTTPURLResponse else { throw GitHubError.invalidResponse }
    return (data, http)
  }
}

#if DEBUG
  /// A server of one's own in GitHub's place, to try the apps signed in without an account: `GITHUB_STAND_IN` is its
  /// address (`http://127.0.0.1:8765`, this device only), and a request to api.github.com goes to `/api.github.com/…`
  /// there. Release builds have none of it.
  enum GitHubStandIn {
    static let address: URL? = ProcessInfo.processInfo.environment["GITHUB_STAND_IN"]
      .flatMap(URL.init(string:)).flatMap { ["127.0.0.1", "localhost"].contains($0.host ?? "") ? $0 : nil }

    static func redirect(_ request: URLRequest) -> URLRequest {
      guard let address, let url = request.url, let host = url.host, host == "github.com" || host.hasSuffix(".github.com"),
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
      else { return request }
      parts.percentEncodedPath = "/" + host + parts.percentEncodedPath
      parts.scheme = address.scheme
      parts.host = address.host
      parts.port = address.port
      var request = request
      request.url = parts.url
      return request
    }
  }
#endif

extension URLRequest {
  /// The app's bundle identifier and version. GitHub requires a User-Agent and refuses API calls
  /// whose agent starts with `Git/`, which URLSession's default (the app's name) is for an app
  /// called Git.
  static let gitHubUserAgent: String = {
    let bundle = Bundle.main
    let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    return "\(bundle.bundleIdentifier ?? "GitHubKit")/\(version) GitHubKit"
  }()

  /// A request to GitHub, with the app's User-Agent.
  static func gitHub(_ url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    request.setValue(gitHubUserAgent, forHTTPHeaderField: "User-Agent")
    return request
  }

  /// A form-encoded POST that asks for JSON back, as GitHub's OAuth endpoints take.
  static func form(_ url: URL, _ fields: [(String, String)]) -> URLRequest {
    var request = URLRequest.gitHub(url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    request.httpBody = fields
      .map { key, value in
        "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
      }
      .joined(separator: "&")
      .data(using: .utf8)
    return request
  }
}
