#if os(iOS)
  import TodayCore
  import TodayShared
  import Foundation
  import AVFoundation
  import UserNotifications
  import os
  #if canImport(AlarmKit)
    import ActivityKit
  #endif

  /// The tones bundled with the app (made by `Tools/make_alarm_sounds.py`). AlarmKit can ring the system alarm sound or a
  /// sound file from the app, but not Apple's ringtones. Alarm tones are 28 seconds for alarms and timers; event and
  /// reminder tones are short notification sounds.
  package struct AlarmSound: Identifiable, Hashable {
    package enum Kind: Hashable { case alarm, event, reminder }

    package let name: String
    package let kind: Kind
    package var id: String { name }
    package var file: String { name.replacingOccurrences(of: " ", with: "") }

    package static let alarms: [AlarmSound] = [
      "Daybreak", "Chimes", "Marimba", "Glass", "Ripple", "Morning Piano", "Beacon", "Crystal",
      "Sunrise", "Harp", "Music Box", "Steel Drum", "Vibes", "Birdsong", "Classic", "Pulse",
    ].map { AlarmSound(name: $0, kind: .alarm) }

    package static let events: [AlarmSound] = [
      "Heads Up", "Doorbell", "Agenda", "Bloom", "Knock", "Prelude", "Signal", "Arrival",
    ].map { AlarmSound(name: $0, kind: .event) }

    package static let reminders: [AlarmSound] = [
      "Ping", "Note", "Tap", "Pop", "Drop", "Glint", "Nudge", "Pluck",
    ].map { AlarmSound(name: $0, kind: .reminder) }

    package static let all = alarms + events + reminders
    private static let byName: [String: AlarmSound] = Dictionary(
      all.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

    /// The tone saved on an alarm; nil for the system default (or a name that no longer exists).
    package static func named(_ name: String) -> AlarmSound? { byName[name] }

    package var url: URL? { Bundle.main.url(forResource: file, withExtension: "caf") }

    package var notificationSound: UNNotificationSound {
      UNNotificationSound(named: UNNotificationSoundName(file + ".caf"))
    }

    #if canImport(AlarmKit)
      package var alertSound: ActivityKit.AlertConfiguration.AlertSound { .named(file + ".caf") }
    #endif
  }

  @MainActor
  package protocol SoundPreviewing: AnyObject {
    func play(_ sound: AlarmSound)
    func stop()
  }

  /// Plays a tone for a few seconds while the user is choosing one, and stops when it is told to or the screen goes.
  @MainActor
  package final class SoundPreview: SoundPreviewing {
    private final class Engine: @unchecked Sendable {
      private let queue = DispatchQueue(
        label: "com.luworks.today.soundPreview", qos: .userInitiated)
      private let generation = OSAllocatedUnfairLock(initialState: UInt64(0))
      private var player: AVAudioPlayer?

      deinit { player?.stop() }

      func play(url: URL) {
        let token = generation.withLock { value -> UInt64 in
          value &+= 1
          return value
        }
        queue.async { [weak self] in
          guard let self else { return }
          self.player?.stop()
          self.player = nil
          guard self.isCurrent(token) else { return }
          try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
          try? AVAudioSession.sharedInstance().setActive(true)
          guard self.isCurrent(token) else { return }
          guard let next = try? AVAudioPlayer(contentsOf: url) else { return }
          next.prepareToPlay()
          guard self.isCurrent(token) else { return }
          next.play()
          self.player = next
        }
      }

      func stop() {
        generation.withLock { $0 &+= 1 }
        queue.async { [self] in
          self.player?.stop()
          self.player = nil
        }
      }

      private func isCurrent(_ token: UInt64) -> Bool {
        generation.withLock { $0 == token }
      }
    }

    private let engine = Engine()

    package init() {}

    package func play(_ sound: AlarmSound) {
      guard let url = sound.url else {
        stop()
        return
      }
      engine.play(url: url)
    }

    package func stop() { engine.stop() }
  }

#endif
