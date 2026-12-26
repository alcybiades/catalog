import AppKit
import AuthenticationServices
import CryptoKit

/// Where Catalog Cloud is and how to sign in to it. Neither value is in the
/// repository: they come from the build (`make app CLOUD_URL=…
/// GOOGLE_CLIENT_ID=…`, into Info.plist) or, over that, from
/// `defaults write <bundle id> cloudURL …`. In test mode only
/// `CATALOG_CLOUD_URL` counts.
struct CloudConfiguration {
    var url: URL
    var clientID: String
    /// Google's "Desktop app" clients redirect to a port on this Mac and may
    /// have a secret (which Google doesn't treat as one); "iOS" clients, which
    /// Macs can use too, redirect to a URL scheme and have none.
    var isDesktopClient: Bool
    var clientSecret: String?

    static let current: CloudConfiguration? = {
        if AppState.isTesting {
            return ProcessInfo.processInfo.environment["CATALOG_CLOUD_URL"].flatMap(URL.init)
                .map { CloudConfiguration(url: $0, clientID: "test", isDesktopClient: false) }
        }
        func value(_ key: String, _ plist: String) -> String? {
            let text = AppState.defaults.string(forKey: key) ?? Bundle.main.object(forInfoDictionaryKey: plist) as? String
            return text.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let url = value("cloudURL", "CatalogCloudURL").flatMap(URL.init), url.scheme == "https",
              url.host != nil else { return nil }
        // Without a client ID the window opens, and signing in says why it can't.
        return CloudConfiguration(url: url, clientID: value("cloudGoogleClientID", "CatalogGoogleClientID") ?? "",
                                  isDesktopClient: value("cloudGoogleClientType", "CatalogGoogleClientType") == "desktop",
                                  clientSecret: value("cloudGoogleClientSecret", "CatalogGoogleClientSecret"))
    }()
}

/// Google's sign-in for apps: its page in the browser, with PKCE, ending in
/// an ID token that the server checks. Catalog never sees the password and
/// asks for nothing but who the person is.
@MainActor
final class CloudSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    enum Failure: Error { case cancelled, declined(String) }

    private weak var window: NSWindow?
    private var session: ASWebAuthenticationSession?

    init(window: NSWindow?) { self.window = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window ?? ASPresentationAnchor() }

    func idToken(_ configuration: CloudConfiguration) async throws -> String {
        // Automated runs sign in to a local server's stand-in (`dev:<address>`).
        if AppState.isTesting { return "dev:" + (ProcessInfo.processInfo.environment["CATALOG_CLOUD_TEST_USER"] ?? "test@example.com") }

        guard !configuration.clientID.isEmpty else { throw SyncError.refused("not_configured") }
        let verifier = MCPOAuth.randomString(32), state = MCPOAuth.randomString(16)
        func address(_ redirect: String) -> URL {
            var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            components.queryItems = [
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "client_id", value: configuration.clientID),
                URLQueryItem(name: "redirect_uri", value: redirect),
                URLQueryItem(name: "scope", value: "openid email profile"),
                URLQueryItem(name: "code_challenge", value: Data(SHA256.hash(data: Data(verifier.utf8))).base64URL),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "state", value: state),
                URLQueryItem(name: "prompt", value: "select_account"),
            ]
            return components.url!
        }

        let redirect: String, reply: [String: String]
        if configuration.isDesktopClient {
            let receiver = try LoopbackReceiver()
            defer { receiver.cancel() }
            redirect = "http://127.0.0.1:\(try await receiver.start())/callback"
            NSWorkspace.shared.open(address(redirect))
            reply = try await receiver.callback(timeout: 600)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            let scheme = configuration.clientID.split(separator: ".").reversed().joined(separator: ".")
            redirect = scheme + ":/oauth2redirect"
            reply = try await browse(address(redirect), scheme: scheme)
        }
        if let error = reply["error"] { throw error == "access_denied" ? Failure.cancelled : Failure.declined(error) }
        guard reply["state"] == state, let code = reply["code"] else { throw Failure.declined("unexpected reply") }

        var form = ["grant_type": "authorization_code", "code": code, "client_id": configuration.clientID,
                    "redirect_uri": redirect, "code_verifier": verifier]
        if let secret = configuration.clientSecret { form["client_secret"] = secret }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        request.httpBody = Data(form.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed)!)" }.joined(separator: "&").utf8)
        let (data, _) = try await CloudClient(base: configuration.url, token: nil).send(request)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let token = json?["id_token"] as? String else { throw Failure.declined(json?["error"] as? String ?? "no ID token") }
        return token
    }

    private func browse(_ url: URL, scheme: String) async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) { callback, error in
                    if let callback {
                        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
                        continuation.resume(returning: Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 }))
                    } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                        continuation.resume(throwing: Failure.cancelled)
                    } else {
                        continuation.resume(throwing: Failure.declined(error?.localizedDescription ?? "no reply"))
                    }
                }
                session.presentationContextProvider = self
                self.session = session
                if !session.start() { session.cancel() }
            }
        } onCancel: { Task { @MainActor in self.session?.cancel() } }
    }
}

/// The session token: in the Keychain, or in memory in test runs.
enum CloudKeychain {
    private static let service = (Bundle.main.bundleIdentifier ?? "com.grant.catalog") + ".cloud"
    nonisolated(unsafe) private static var memory: Data?

    static func read() -> CloudSession? {
        if AppState.isTesting { return memory.flatMap { try? JSONDecoder().decode(CloudSession.self, from: $0) } }
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "session",
                                      kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(CloudSession.self, from: data)
    }

    static func write(_ session: CloudSession?) {
        let data = session.flatMap { try? JSONEncoder().encode($0) }
        if AppState.isTesting { memory = data; return }
        let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "session"]
        SecItemDelete(base as CFDictionary)
        guard let data else { return }
        var item = base
        item[kSecValueData] = data
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel] = "Catalog Cloud sign-in"
        SecItemAdd(item as CFDictionary, nil)
    }
}
