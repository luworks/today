/// The editor keeps the original value, including estimates outside the menu presets.
package struct ReminderEstimate {
  package let original: Int
  package var selection: Int?

  package init(minutes: Int = GapFit.unstatedMinutes) {
    original = minutes
    selection = minutes > 0 && minutes != GapFit.unstatedMinutes ? minutes : nil
  }

  package var minutes: Int {
    selection ?? (original <= 0 ? original : GapFit.unstatedMinutes)
  }

  package var choices: [Int] {
    let presets = [5, 10, 15, 20, 30, 45, 60, 90, 120, 180]
    guard original > 0, original != GapFit.unstatedMinutes, !presets.contains(original)
    else { return presets }
    return (presets + [original]).sorted()
  }

  package var label: String {
    selection.map { DurationLabel.text(minutes: $0) } ?? "Not set"
  }

  /// Undo the estimate alone, even if other fields were edited in the same save.
  package func previousMinutes(saved: TaskSnapshot, current: TaskSnapshot) -> Int? {
    guard original != minutes, saved.durationMinutes == minutes, current == saved else {
      return nil
    }
    return original
  }
}
