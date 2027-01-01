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
public protocol OfflineModelDriving: AnyObject {
  var state: OfflineModelState { get }
  func refreshStatus()
  func downloadModel()
  func cancelDownload()
  func deleteModel()
  func generate(_ request: LocalGeneration) async throws -> String
  func takeMemoryFailure() -> Bool
}

@MainActor
@Observable
public final class OfflineModelController {
  public static let shared = OfflineModelController()

  public private(set) var state: OfflineModelState = .unsupported
  @ObservationIgnored private var driver: (any OfflineModelDriving)?

  private init() {}

  public var isReady: Bool { state == .ready }

  public func install(_ driver: any OfflineModelDriving) {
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

  public func generate(_ request: LocalGeneration) async throws -> String {
    guard let driver, state == .ready else { throw ModelClientError.unavailable }
    return try await driver.generate(request)
  }

  public func takeMemoryFailure() -> Bool { driver?.takeMemoryFailure() ?? false }
}
