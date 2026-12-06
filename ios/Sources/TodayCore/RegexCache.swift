import Foundation
import os

/// Thread-safe cache of compiled `NSRegularExpression` instances keyed by pattern and options.
public enum RegexCache {
  private struct Key: Hashable, Sendable {
    let pattern: String
    let caseInsensitive: Bool
  }

  private struct Store: @unchecked Sendable {
    var cache: [Key: NSRegularExpression] = [:]
  }

  private static let store = OSAllocatedUnfairLock(initialState: Store())

  public static func regex(
    _ pattern: String, caseInsensitive: Bool = false
  ) -> NSRegularExpression? {
    let key = Key(pattern: pattern, caseInsensitive: caseInsensitive)
    if let cached = store.withLock({ $0.cache[key] }) {
      return cached
    }
    let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
    guard let compiled = try? NSRegularExpression(pattern: pattern, options: options) else {
      return nil
    }
    return store.withLock { state in
      if let existing = state.cache[key] { return existing }
      state.cache[key] = compiled
      return compiled
    }
  }

  public static func firstMatch(
    _ pattern: String, in text: String, caseInsensitive: Bool = false
  ) -> NSTextCheckingResult? {
    guard let re = regex(pattern, caseInsensitive: caseInsensitive) else { return nil }
    return re.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count))
  }

  public static func firstRange(
    _ pattern: String, in text: String, caseInsensitive: Bool = false
  ) -> Range<String.Index>? {
    guard let match = firstMatch(pattern, in: text, caseInsensitive: caseInsensitive) else {
      return nil
    }
    return Range(match.range, in: text)
  }

  public static func containsMatch(
    _ pattern: String, in text: String, caseInsensitive: Bool = false
  ) -> Bool {
    firstMatch(pattern, in: text, caseInsensitive: caseInsensitive) != nil
  }

  public static func matches(
    _ pattern: String, in text: String, caseInsensitive: Bool = false
  ) -> [NSTextCheckingResult] {
    guard let re = regex(pattern, caseInsensitive: caseInsensitive) else { return [] }
    return re.matches(in: text, range: NSRange(location: 0, length: text.utf16.count))
  }

  public static func numberOfMatches(
    _ pattern: String, in text: String, caseInsensitive: Bool = false
  ) -> Int {
    guard let re = regex(pattern, caseInsensitive: caseInsensitive) else { return 0 }
    return re.numberOfMatches(in: text, range: NSRange(location: 0, length: text.utf16.count))
  }

  public static func replacingMatches(
    _ pattern: String, in text: String, with template: String, caseInsensitive: Bool = false
  ) -> String {
    guard let re = regex(pattern, caseInsensitive: caseInsensitive) else { return text }
    let range = NSRange(location: 0, length: text.utf16.count)
    guard re.firstMatch(in: text, range: range) != nil else { return text }
    return re.stringByReplacingMatches(in: text, range: range, withTemplate: template)
  }
}
