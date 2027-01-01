import Foundation
import Observation
import TodayCore

public enum OfflineModelState: Equatable, Sendable {
  case unsupported
  case notDownloaded
  case downloading(Double)
  case ready
  case failed(String)

  public var statusLabel: String {
    switch self {
    case .unsupported: "Unavailable"
    case .notDownloaded: "Not Downloaded"
    case .downloading(let fraction): "\(Int((fraction * 100).rounded()))%"
    case .ready: "Ready"
    case .failed: "Failed"
    }
  }
}

@MainActor
public protocol OfflineCaptureDriving: AnyObject {
  var state: OfflineModelState { get }
  func refreshStatus()
  func downloadModel()
  func cancelDownload()
  func deleteModel()
  func extractCaptures(for text: String, now: Date, calendar: Calendar) async -> [Capture]
  func extractQuery(for text: String, now: Date, calendar: Calendar) async -> OfflineQuery?
  func takeMemoryFailure() -> Bool
}

@MainActor
@Observable
public final class OfflineModelController {
  public static let shared = OfflineModelController()

  public private(set) var state: OfflineModelState = .unsupported
  @ObservationIgnored private var driver: (any OfflineCaptureDriving)?

  private init() {}

  public var isReady: Bool { state == .ready }

  public func install(_ driver: any OfflineCaptureDriving) {
    self.driver = driver
    driver.refreshStatus()
    state = driver.state
  }

  public func syncState(_ newState: OfflineModelState) {
    state = newState
  }

  public func refreshStatus() {
    driver?.refreshStatus()
    state = driver?.state ?? .unsupported
  }

  public func downloadModel() {
    driver?.downloadModel()
    state = driver?.state ?? .unsupported
  }

  public func cancelDownload() {
    driver?.cancelDownload()
    state = driver?.state ?? .unsupported
  }

  public func deleteModel() {
    driver?.deleteModel()
    state = driver?.state ?? .unsupported
  }

  public func extractQuery(for text: String, now: Date, calendar: Calendar) async -> OfflineQuery? {
    guard let driver, state == .ready else { return nil }
    return await driver.extractQuery(for: text, now: now, calendar: calendar)
  }

  public func takeMemoryFailure() -> Bool { driver?.takeMemoryFailure() ?? false }

  public func extractCaptures(for text: String, now: Date, calendar: Calendar) async -> [Capture] {
    guard let driver, state == .ready else { return [] }
    return await driver.extractCaptures(for: text, now: now, calendar: calendar)
  }
}
