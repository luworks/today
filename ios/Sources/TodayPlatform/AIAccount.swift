#if os(iOS)
  import Foundation
  import Observation
  import Security
  import TodayCore
  import os

  public enum AIService {
    public static var endpoint: URL? {
      guard let raw = Bundle.main.object(forInfoDictionaryKey: "TodayAIEndpoint") as? String,
        let url = URL(string: raw), url.scheme == "https", url.host != nil,
        url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
      else { return nil }
      return url
    }

    public typealias Session = LunaSession
    private static let legacyConsentKey = "today.ai.uploadConsent"
    private static let service = "com.luworks.today.ai-session"
    private static var query: [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
        kSecAttrAccount as String: "bearer",
      ]
    }
    private struct SessionCache: Sendable {
      var loaded = false
      var session: Session?
      var generation: UInt64 = 0
    }
    private static let sessionCache = OSAllocatedUnfairLock(initialState: SessionCache())

    private static func readKeychainSession() -> (cacheable: Bool, session: Session?) {
      var q = query
      q[kSecReturnData as String] = true
      q[kSecMatchLimit as String] = kSecMatchLimitOne
      var result: CFTypeRef?
      let status = SecItemCopyMatching(q as CFDictionary, &result)
      if status == errSecItemNotFound { return (true, nil) }
      guard status == errSecSuccess else { return (false, nil) }
      guard let data = result as? Data,
        let session = Session.restore(
          from: data, legacyConsent: UserDefaults.standard.object(forKey: legacyConsentKey) as? Bool
        )
      else { return (true, nil) }
      return (true, session)
    }

    public static var credentials: Session? {
      let snapshot = sessionCache.withLock { $0 }
      let session: Session?
      if snapshot.loaded {
        session = snapshot.session
      } else {
        let fetched = readKeychainSession()
        if fetched.cacheable {
          session = sessionCache.withLock { state in
            if state.generation == snapshot.generation {
              state.loaded = true
              state.session = fetched.session
              return fetched.session
            }
            return state.loaded ? state.session : fetched.session
          }
        } else {
          session = nil
        }
      }
      return session
    }
    public static var bearer: String? { credentials?.token }
    static func store(_ session: Session) throws {
      let data = try JSONEncoder().encode(session)
      let status = SecItemUpdate(
        query as CFDictionary,
        [
          kSecValueData as String: data,
          kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ] as CFDictionary)
      if status == errSecItemNotFound {
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw Failure.storage }
      } else if status != errSecSuccess {
        throw Failure.storage
      }
      UserDefaults.standard.removeObject(forKey: legacyConsentKey)
      sessionCache.withLock { state in
        state.loaded = true
        state.session = session
        state.generation &+= 1
      }
    }
    static func clear() {
      let status = SecItemDelete(query as CFDictionary)
      if status != errSecSuccess && status != errSecItemNotFound {
        // A failed Keychain deletion must not restore a signed-out account on launch.
        UserDefaults.standard.set(false, forKey: legacyConsentKey)
      }
      sessionCache.withLock { state in
        state.loaded = true
        state.session = nil
        state.generation &+= 1
      }
    }
    public enum Failure: LocalizedError {
      case configuration, network, storage, server(String)
      public var errorDescription: String? {
        switch self {
        case .configuration: return "The AI service is not configured."
        case .network: return "Could not connect to the AI service. Please try again."
        case .storage: return "Could not save the AI session securely."
        case .server(let code):
          switch code {
          case "invalid_audio", "audio_too_large": return "Try recording a shorter voice message."
          case "no_speech": return "No speech detected. Please try again."
          case "invalid_credentials":
            return "Check your username and password (at least 12 characters)."
          case "session_expired", "sign_in_required":
            return "Your AI session ended. Please sign in again."
          case "username_unavailable": return "That username is already in use."
          case "registration_closed": return "New AI accounts are currently limited."
          case "rate_limit": return "Too many attempts. Please try again later."
          case "service_budget_exhausted": return "The AI service usage limit has been reached."
          default: return "The AI service is temporarily unavailable."
          }
        }
      }
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
      func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
      ) { completionHandler(nil) }
    }
    /// Reuse a live connection across sign-in, transcription, Decisions and Responses.
    /// Only the individual request knows the bearer. No preflight is sent while typing.
    static let network: URLSession = {
      let config = URLSessionConfiguration.ephemeral
      config.urlCache = nil
      config.httpCookieStorage = nil
      config.urlCredentialStorage = nil
      config.waitsForConnectivity = false
      // Allow the longest request (40 s for transcription) plus transport cleanup.
      // Decisions and PiAgent enforce their own 1.5 s and 30 s wall-clock deadlines.
      config.timeoutIntervalForResource = 45
      return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()
    @MainActor public static func transcribe(_ audio: Data) async throws -> String {
      guard let bearer else { throw Failure.server("sign_in_required") }
      guard LunaTranscription.accepts(byteCount: audio.count) else {
        throw Failure.server("invalid_audio")
      }
      try Task.checkCancellation()
      let data = try await request(
        path: "v1/transcriptions", bearer: bearer, body: audio, contentType: "audio/mp4",
        timeout: 40)
      try Task.checkCancellation()
      guard credentials?.matches(bearer) == true else { throw CancellationError() }
      guard let text = LunaTranscription.transcript(from: data) else {
        throw Failure.server("no_speech")
      }
      return text
    }

    static func request(
      path: String, method: String = "POST", bearer: String? = nil,
      body: Data? = nil, contentType: String = "application/json", timeout: TimeInterval = 20
    ) async throws -> Data {
      guard let endpoint else { throw Failure.configuration }
      let root = endpoint.deletingLastPathComponent().deletingLastPathComponent()
      var request = URLRequest(url: root.appending(path: path), timeoutInterval: timeout)
      request.httpMethod = method
      request.setValue(contentType, forHTTPHeaderField: "Content-Type")
      request.setValue("Today-iOS/1.0", forHTTPHeaderField: "User-Agent")
      if let bearer {
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
      }
      request.httpBody = body
      let (data, response) = try await network.data(for: request)
      guard let http = response as? HTTPURLResponse else { throw Failure.network }
      if http.statusCode == 401, let bearer {
        await AIAccount.shared.sessionRejected(token: bearer)
        throw Failure.server("session_expired")
      }
      guard data.count < 16000 else { throw Failure.network }
      guard http.statusCode == 200 else {
        struct ErrorBody: Decodable { let error: String }
        throw Failure.server(
          (try? JSONDecoder().decode(ErrorBody.self, from: data).error) ?? "unavailable")
      }
      return data
    }
  }

  @MainActor @Observable public final class AIAccount {
    public static let shared = AIAccount()
    public private(set) var username: String?
    public private(set) var busy = false
    public private(set) var error: String?
    private init() {
      username = AIService.credentials?.username
    }
    public func authenticate(username: String, password: String, register: Bool) async {
      guard !busy else { return }
      busy = true
      error = nil
      defer { busy = false }
      do {
        let data = try await AIService.request(
          path: register ? "auth/register" : "auth/login",
          body: JSONEncoder().encode(["username": username, "password": password]))
        let session = try JSONDecoder().decode(AIService.Session.self, from: data)
        try AIService.store(session)
        self.username = session.username
      } catch { self.error = error.localizedDescription }
    }
    public func refresh() async {
      guard let requestedToken = AIService.bearer else {
        username = nil
        return
      }
      do {
        struct Identity: Decodable { let username: String }
        let data = try await AIService.request(
          path: "auth/session", method: "GET", bearer: requestedToken)
        guard AIService.credentials?.matches(requestedToken) == true else { return }
        username = try JSONDecoder().decode(Identity.self, from: data).username
        error = nil
      } catch {
        guard AIService.credentials?.matches(requestedToken) == true else { return }
        self.error = error.localizedDescription
      }
    }
    func sessionRejected(token: String) {
      guard AIService.credentials?.matches(token) == true else { return }
      clearLocalSession()
      error = AIService.Failure.server("session_expired").localizedDescription
    }
    private func clearLocalSession() {
      AIService.clear()
      username = nil
    }
    public func signOut(deleteAccount: Bool = false) async {
      guard !busy else { return }
      busy = true
      error = nil
      defer { busy = false }
      do {
        _ = try await AIService.request(
          path: deleteAccount ? "auth/account" : "auth/logout",
          method: deleteAccount ? "DELETE" : "POST", bearer: AIService.bearer)
        clearLocalSession()
      } catch {
        self.error = error.localizedDescription
        if !deleteAccount {
          clearLocalSession()
          self.error = "Signed out on this iPhone. Remote sign-out could not be confirmed."
        }
      }
    }
  }
#endif
