import Foundation
import os

private enum TimeZoneCache {
  private static let store = OSAllocatedUnfairLock(initialState: [String: TimeZone?]())

  static func zone(for identifier: String) -> TimeZone? {
    if let hit = store.withLock({ $0[identifier] }) {
      return hit
    }
    let zone = TimeZone(identifier: identifier)
    store.withLock { cache in
      if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
      cache[identifier] = zone
    }
    return zone
  }
}

/// One city of the bundled list (`cities.json`, built by `scripts/build_cities.py` from GeoNames, CC BY 4.0).
public struct CityRecord: Codable, Hashable, Identifiable, Sendable {
  /// GeoNames id; 0 for a city made up from a time zone identifier (see `CityDatabase.city(forKey:)`).
  public let id: Int
  public let name: String
  /// Chinese name when GeoNames has one (simplified or traditional; `CityDatabase` reads either).
  public let zh: String?
  /// ISO country code ("CN"); empty for a made-up city.
  public let cc: String
  /// IANA time zone identifier ("Asia/Shanghai").
  public let tz: String
  public let lat: Double?
  public let lon: Double?
  /// Population rank within the list, 1 = largest.
  public let rank: Int
  public let capital: Bool?

  public init(
    id: Int, name: String, zh: String? = nil, cc: String = "", tz: String, lat: Double? = nil,
    lon: Double? = nil,
    rank: Int = 100_000, capital: Bool? = nil
  ) {
    self.id = id
    self.name = name
    self.zh = zh
    self.cc = cc
    self.tz = tz
    self.lat = lat
    self.lon = lon
    self.rank = rank
    self.capital = capital
  }

  /// What World Clock saves: "g1816670" for a listed city, the time zone identifier for a made-up one.
  public var key: String { id > 0 ? "g\(id)" : tz }

  public var isCapital: Bool { capital == true }
  public var timeZone: TimeZone? { TimeZoneCache.zone(for: tz) }

  /// Sort weight for results: capitals count as much larger cities (smaller is better).
  public var importance: Int { rank - (isCapital ? 250 : 0) }
}

/// The offline city list: search that understands English and Chinese names, countries and diacritics, the time zone of
/// the device mapped to a city, and the saved list's migration from time zone identifiers.
public struct CityDatabase: Sendable {
  public let cities: [CityRecord]
  private let byKey: [String: CityRecord]
  private let citiesByImportance: [CityRecord]
  private let searchIndex: LazySearchIndex

  private struct Folded: Sendable {
    var name: String
    var words: [String]
    var zhHans: String
    var tz: String
  }

  private struct CountryNames: Sendable {
    let en: String
    let zh: String
  }

  private struct SearchIndex: Sendable {
    let folded: [String: Folded]
    let countryNames: [String: CountryNames]
  }

  private final class LazySearchIndex: Sendable {
    private let lock = OSAllocatedUnfairLock<SearchIndex?>(initialState: nil)

    func get(cities: [CityRecord]) -> SearchIndex {
      if let existing = lock.withLock({ $0 }) {
        return existing
      }
      let built = Self.build(cities: cities)
      return lock.withLock { state in
        if let existing = state { return existing }
        state = built
        return built
      }
    }

    private static func build(cities: [CityRecord]) -> SearchIndex {
      var folds: [String: Folded] = Dictionary(minimumCapacity: cities.count)
      var countries: [String: CountryNames] = [:]
      let en = Locale(identifier: "en_US")
      let zh = Locale(identifier: "zh_Hans")
      // One conversion for all Chinese names: a transform per name would take seconds.
      let simplifiedNames = CityDatabase.simplified(
        cities.map { $0.zh ?? "" }.joined(separator: "\n")
      ).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
      for (i, c) in cities.enumerated() {
        let name = CityDatabase.fold(c.name)
        folds[c.key] = Folded(
          name: name, words: name.split(separator: " ").map(String.init),
          zhHans: i < simplifiedNames.count ? CityDatabase.fold(simplifiedNames[i]) : "",
          tz: CityDatabase.fold(c.tz.replacingOccurrences(of: "_", with: " ")))
        if countries[c.cc] == nil, !c.cc.isEmpty {
          countries[c.cc] = CountryNames(
            en: CityDatabase.fold(en.localizedString(forRegionCode: c.cc) ?? c.cc),
            zh: CityDatabase.fold(zh.localizedString(forRegionCode: c.cc) ?? ""))
        }
      }
      return SearchIndex(folded: folds, countryNames: countries)
    }
  }

  public init(cities: [CityRecord]) {
    self.cities = cities
    var keys: [String: CityRecord] = Dictionary(minimumCapacity: cities.count)
    for city in cities { keys[city.key] = city }
    byKey = keys
    citiesByImportance = cities.sorted { a, b in
      a.importance != b.importance ? a.importance < b.importance : a.id < b.id
    }
    searchIndex = LazySearchIndex()
  }

  public static func decode(_ data: Data) throws -> CityDatabase {
    CityDatabase(cities: try JSONDecoder().decode([CityRecord].self, from: data))
  }

  // MARK: Text

  /// Lowercase, no diacritics, no apostrophes or hyphens, single spaces: "Xi’an" and "xian", "São Paulo" and "sao paulo" meet.
  public static func fold(_ text: String) -> String {
    guard !text.isEmpty else { return "" }
    let source =
      text.allSatisfy(\.isASCII)
      ? text
      : text.folding(
        options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    var out = String()
    out.reserveCapacity(source.utf8.count)
    var pendingSpace = false
    for scalar in source.unicodeScalars {
      switch scalar.value {
      case 0x27, 0x2019, 0x2018, 0x02BB, 0x2E, 0x2C:
        continue
      case 0x20, 0x2D:
        if !out.isEmpty { pendingSpace = true }
      case 0x41...0x5A:
        if pendingSpace {
          out.append(" ")
          pendingSpace = false
        }
        if let lower = UnicodeScalar(scalar.value + 32) {
          out.unicodeScalars.append(lower)
        }
      default:
        if pendingSpace {
          out.append(" ")
          pendingSpace = false
        }
        out.unicodeScalars.append(scalar)
      }
    }
    return out
  }

  /// Traditional characters to simplified, so "紐約" and "纽约" are the same search.
  public static func simplified(_ text: String) -> String {
    guard !text.isEmpty else { return text }
    return text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
  }

  /// Traditional characters for readers who use them.
  public static func traditional(_ text: String) -> String {
    guard !text.isEmpty else { return text }
    return text.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? text
  }

  /// The city's name as the reader's language writes it: Chinese for a Chinese interface (script by the locale), else English.
  public func displayName(_ city: CityRecord, locale: Locale = .current) -> String {
    guard locale.language.languageCode?.identifier == "zh", let zh = city.zh else {
      return city.name
    }
    return locale.language.script?.identifier == "Hant" || locale.region?.identifier == "TW"
      || locale.region?.identifier == "HK"
      ? Self.traditional(zh) : Self.simplified(zh)
  }

  /// "China", "中国": the country of a city in the reader's language.
  public static func countryName(_ cc: String, locale: Locale = .current) -> String {
    cc.isEmpty ? "" : (locale.localizedString(forRegionCode: cc) ?? cc)
  }

  // MARK: Lookup

  public func city(forKey key: String) -> CityRecord? {
    if let hit = byKey[key] { return hit }
    return madeUp(fromIdentifier: key)
  }

  /// A city for a time zone identifier that no listed city uses ("Pacific/Chatham" → "Chatham").
  private func madeUp(fromIdentifier identifier: String) -> CityRecord? {
    guard TimeZoneCache.zone(for: identifier) != nil,
      let name = WorldClock.cityName(fromIdentifier: identifier)
    else { return nil }
    return CityRecord(id: 0, name: name, tz: identifier)
  }

  /// The listed city that stands for a time zone: the one named like the zone ("Los Angeles" for America/Los_Angeles),
  /// else the most important one in it. A zone no city uses gets a made-up city named after the zone.
  public func city(forTimeZone identifier: String) -> CityRecord? {
    let inZone = cities.filter { $0.tz == identifier }
    let zoneName = WorldClock.cityName(fromIdentifier: identifier).map(Self.fold)
    if let named = inZone.first(where: { Self.fold($0.name) == zoneName }) { return named }
    if let best = inZone.min(by: { $0.importance < $1.importance }) { return best }
    return madeUp(fromIdentifier: identifier)
  }

  /// The saved list after an update: old entries are time zone identifiers ("Asia/Tokyo"), new ones city keys ("g1850147").
  /// Identifiers become the city that stands for the zone, unknown entries are dropped, duplicates collapse, order stays.
  public func migrate(_ stored: [String]?) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for entry in stored ?? [] {
      let key: String?
      if byKey[entry] != nil {
        key = entry
      } else if entry.hasPrefix("g"), Int(entry.dropFirst()) != nil {
        key = nil
      }  // a listed city this version no longer has
      else {
        key = city(forTimeZone: entry)?.key
      }
      if let key, seen.insert(key).inserted { out.append(key) }
    }
    return out
  }

  // MARK: Search

  /// Cities for a query, best first. Matches English and Chinese names (also traditional), country names in either
  /// language ("china", "中国"), and time zone names; ignores case and diacritics. Order: exact name, name start, word start,
  /// Chinese name, name contains, country, time zone; inside each, bigger cities and capitals first. An empty query lists
  /// everything, most important first.
  public func search(_ query: String, limit: Int? = nil) -> [CityRecord] {
    let q = Self.fold(query)
    if q.isEmpty {
      return limit.map { Array(citiesByImportance.prefix($0)) } ?? citiesByImportance
    }
    let index = searchIndex.get(cities: cities)
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let qHans = trimmed.allSatisfy(\.isASCII) ? q : Self.fold(Self.simplified(trimmed))
    var ranked: [(tier: Int, city: CityRecord)] = []
    for city in cities {
      guard let f = index.folded[city.key] else { continue }
      let tier: Int?
      if f.name == q {
        tier = 0
      } else if f.name.hasPrefix(q) {
        tier = 1
      } else if f.words.contains(where: { $0.hasPrefix(q) }) {
        tier = 2
      } else if !f.zhHans.isEmpty, f.zhHans == qHans {
        tier = 0
      } else if !f.zhHans.isEmpty, f.zhHans.hasPrefix(qHans) {
        tier = 1
      } else if f.name.contains(q) {
        tier = 3
      } else if !f.zhHans.isEmpty, f.zhHans.contains(qHans) {
        tier = 3
      } else if q.count >= 2, let country = index.countryNames[city.cc],
        country.en.contains(q) || (!country.zh.isEmpty && country.zh.contains(qHans))
      {
        tier = 4
      } else if q.count >= 2, f.tz.contains(q) {
        tier = 5
      } else {
        tier = nil
      }
      if let tier { ranked.append((tier, city)) }
    }
    ranked.sort { a, b in
      a.tier != b.tier
        ? a.tier < b.tier
        : (a.city.importance != b.city.importance
          ? a.city.importance < b.city.importance : a.city.id < b.city.id)
    }
    let result = ranked.map(\.city)
    return limit.map { Array(result.prefix($0)) } ?? result
  }
}
