import Foundation
import TodayCore
import TodayShared

// The buffer in front of the Activity store. Pure Foundation: the clock-driven flush is injected, so tests run it by hand.
// The app side (store location, background task, Settings, outbox import) is `ActivityCenter.swift`.

private final class ActivityRecorderBufferState: @unchecked Sendable {
  private let lock = NSLock()
  private var buffer: [ActivityEvent] = []
  private var flushScheduled = false
  private var writeFailures = 0
  private var discardEpoch: UInt64 = 0

  func append(_ event: ActivityEvent, maxBuffered: Int) -> (full: Bool, needsSchedule: Bool) {
    lock.lock()
    defer { lock.unlock() }
    buffer.append(event)
    let full = buffer.count >= maxBuffered
    let needsSchedule = !flushScheduled && !full
    if needsSchedule { flushScheduled = true }
    return (full, needsSchedule)
  }

  func drainForFlush() -> (batch: [ActivityEvent], epoch: UInt64) {
    lock.lock()
    defer { lock.unlock() }
    let batch = buffer
    buffer = []
    flushScheduled = false
    return (batch, discardEpoch)
  }

  var currentEpoch: UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return discardEpoch
  }

  func recordSuccess(epoch: UInt64) {
    lock.lock()
    defer { lock.unlock() }
    if discardEpoch == epoch { writeFailures = 0 }
  }

  func recordFailure(batch: [ActivityEvent], epoch: UInt64) {
    lock.lock()
    defer { lock.unlock() }
    guard discardEpoch == epoch else { return }
    writeFailures += 1
    buffer.insert(contentsOf: batch, at: 0)
  }

  func discard() {
    lock.lock()
    defer { lock.unlock() }
    buffer = []
    discardEpoch &+= 1
  }

  var failureCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return writeFailures
  }

  var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return buffer.count
  }
}

/// Collects events in memory and writes them in one transaction every second or two, or when asked (app goes to the
/// background, the Activity screen opens, an export starts). Respects the user's settings: paused or switched-off categories
/// are dropped before they are buffered.
@MainActor
public final class ActivityRecorder {
  public typealias Scheduler =
    @MainActor (_ delay: TimeInterval, _ work: @escaping @MainActor @Sendable () -> Void) -> Void

  /// One id per app launch.
  public let session: String
  private let store: ActivityStoring?
  private let settings: () -> ActivitySettings
  private let schedule: Scheduler
  private let state = ActivityRecorderBufferState()
  private let writeQueue = DispatchQueue(
    label: "com.luworks.today.activity.recorder.write", qos: .utility)

  /// Seconds between a first buffered event and the write.
  public var flushDelay: TimeInterval = 1.5
  /// A buffer this long is written at once.
  public var maxBuffered = 200
  /// Called after a write with the number of new events (the app uses it to refresh counts).
  public var didFlush: ((Int) -> Void)?
  public var writeFailures: Int { state.failureCount }

  public init(
    store: ActivityStoring?, session: String = UUID().uuidString,
    settings: @escaping () -> ActivitySettings = { ActivitySettings() },
    schedule: @escaping Scheduler = { delay, work in
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { work() }
    }
  ) {
    self.store = store
    self.session = session
    self.settings = settings
    self.schedule = schedule
  }

  public var isAvailable: Bool { store != nil }

  /// Whether an event of this tier would be kept right now.
  public func isRecording(_ tier: ActivityTier) -> Bool { store != nil && settings().records(tier) }

  /// Buffers the event unless its category is off. Returns whether it was kept.
  @discardableResult
  public func record(_ event: ActivityEvent) -> Bool {
    guard store != nil, settings().records(event.tierValue) else { return false }
    var e = event
    if e.session == nil { e.session = session }
    let (full, needsSchedule) = state.append(e, maxBuffered: maxBuffered)
    if full {
      flush()
    } else if needsSchedule {
      schedule(flushDelay) { [weak self] in self?.flushAsync() }
    }
    return true
  }

  /// Drains the buffer and writes to a `Sendable` store on a background serial queue so periodic
  /// flushes never block `@MainActor`. Falls back to synchronous `flush()` for non-`Sendable`
  /// test doubles.
  public func flushAsync() {
    guard let sendableStore = store as? (any ActivityStoring & Sendable) else {
      _ = flush()
      return
    }
    let (batch, epoch) = state.drainForFlush()
    guard !batch.isEmpty else { return }
    let state = self.state
    writeQueue.async { [weak self] in
      guard state.currentEpoch == epoch else { return }
      do {
        let inserted = try sendableStore.insert(batch)
        state.recordSuccess(epoch: epoch)
        Task { @MainActor [weak self] in
          self?.didFlush?(inserted)
        }
      } catch {
        state.recordFailure(batch: batch, epoch: epoch)
      }
    }
  }

  /// Writes what is buffered, now. Owned by the app lifecycle actor; nothing happens when the buffer is empty.
  @discardableResult
  public func flush() -> Bool {
    writeQueue.sync {}
    let (batch, epoch) = state.drainForFlush()
    guard let store else { return false }
    guard !batch.isEmpty else { return true }
    do {
      let inserted = try store.insert(batch)
      state.recordSuccess(epoch: epoch)
      didFlush?(inserted)
      return true
    } catch {
      // Keep the entire batch for a later retry, including after repeated failures.
      state.recordFailure(batch: batch, epoch: epoch)
      return false
    }
  }

  /// Forgets what is waiting to be written (Clear must not let a buffered event come back after it).
  public func discardBuffered() {
    state.discard()
    writeQueue.sync {}
  }

  /// Automatic mutations must wait until the local audit store accepts writes again.
  public var hasWriteFailures: Bool { state.failureCount != 0 }

  public var bufferedCount: Int { state.count }
}
