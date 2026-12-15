import Foundation

/// The Worker owns session validity. Older Keychain records contain the original expiry,
/// which does not reflect server-side extensions.
public struct LunaSession: Codable, Sendable {
  public let token: String
  public let username: String

  /// A previous explicit opt-out requires a new sign-in. Installations without that
  /// preference and existing signed-in users keep their session.
  public static func restore(from data: Data, legacyConsent: Bool?) -> Self? {
    guard legacyConsent != false else { return nil }
    return try? JSONDecoder().decode(Self.self, from: data)
  }

  /// A late response from a previous login must never sign out a newer one.
  public func matches(_ requestedToken: String) -> Bool { token == requestedToken }
}

public enum LunaTranscription {
  public static func accepts(byteCount: Int) -> Bool {
    (1...2_097_152).contains(byteCount)
  }

  public static func transcript(from data: Data) -> String? {
    struct Response: Decodable { let text: String }
    guard let response = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
    let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
  }
}
