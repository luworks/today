import Foundation

/// A proposed change, not permission to write. The caller must revalidate the item and show a preview.
public struct AttachedItemEdit: Equatable {
  public enum Operation: Equatable {
    case move(Date), rename(String), delete, done, reopen, setList(String), setRepeat(String?)
  }
  public var target: String?
  public var operation: Operation?
  public var reason: String

  public init(target: String?, operation: Operation?, reason: String) {
    self.target = target
    self.operation = operation
    self.reason = reason
  }
}

/// Conservative grammar for an explicit reference to the item attached to this conversation.
/// No title-based lookup is used: an attachment must be supplied by stable item ID.
public enum AttachedItemEditing {
  private static let end = #"\s*[.!。！]*\s*$"#
  private static let prefix = #"^(?:(?:please|could you|can you)\s+|(?:请|帮我|请帮我)\s*)?"#
  private static let ref =
    #"(?:it|this|that|this (?:item|reminder|event)|that (?:item|reminder|event)|它|这个|那个|这条|那条|这个提醒|那个提醒|这件事|那件事)"#

  private static let renameENPattern =
    prefix + #"(?:rename|call)\s+"# + ref + #"\s+(?:to|as)\s+(.+?)"# + end
  private static let renameZH1Pattern =
    prefix + #"(?:把|将)\s*"# + ref + #"\s*(?:重命名|改名|改名称)(?:为|成|叫)\s*(.+?)"# + end
  private static let renameZH2Pattern =
    prefix + #"(?:重命名|改名)\s*"# + ref + #"\s*(?:为|成|叫)\s*(.+?)"# + end
  private static let deleteENPattern = prefix + #"(?:delete|remove|cancel)\s+"# + ref + end
  private static let deleteZH1Pattern =
    prefix + #"(?:把|将)\s*"# + ref + #"\s*(?:删掉|删除|取消)"# + end
  private static let deleteZH2Pattern = prefix + #"(?:删除|删掉|取消)\s*"# + ref + end
  private static let doneENPattern =
    prefix + #"(?:mark\s+"# + ref + #"\s+(?:as\s+)?(?:done|complete|completed)|complete\s+"# + ref
    + #")"# + end
  private static let doneZH1Pattern =
    prefix + #"(?:把|将)\s*"# + ref + #"\s*(?:标记为|标为|设为)(?:已完成|完成)"# + end
  private static let doneZH2Pattern = prefix + #"(?:完成|标记完成)\s*"# + ref + end
  private static let moveENPattern =
    prefix + #"(?:move|reschedule|postpone)\s+"# + ref + #"\s+(?:to|until|by)\s+[^;；\n]+"# + end
  private static let moveZHPattern =
    prefix + #"(?:把|将)\s*"# + ref + #"\s*(?:移到|挪到|改到|改成|推到|推迟到|延到)\s*[^;；\n]+"# + end

  private static func captures(_ text: String, _ pattern: String) -> [String]? {
    guard let match = RegexCache.firstMatch(pattern, in: text, caseInsensitive: true) else {
      return nil
    }
    return (1..<match.numberOfRanges).map { index in
      Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
    }
  }

  /// Returns nil for sentences outside this narrow grammar; incomplete requests return a clarification.
  public static func parse(
    _ raw: String, attachedItemID: String?, items: [EditItem], now: Date, calendar: Calendar
  ) -> AttachedItemEdit? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let isASCII = text.allSatisfy(\.isASCII)
    let renameEN = captures(text, renameENPattern)
    let renameZH =
      isASCII ? nil : (captures(text, renameZH1Pattern) ?? captures(text, renameZH2Pattern))
    let delete =
      RegexCache.containsMatch(deleteENPattern, in: text, caseInsensitive: true)
      || (!isASCII
        && (RegexCache.containsMatch(deleteZH1Pattern, in: text, caseInsensitive: true)
          || RegexCache.containsMatch(deleteZH2Pattern, in: text, caseInsensitive: true)))
    let done =
      RegexCache.containsMatch(doneENPattern, in: text, caseInsensitive: true)
      || (!isASCII
        && (RegexCache.containsMatch(doneZH1Pattern, in: text, caseInsensitive: true)
          || RegexCache.containsMatch(doneZH2Pattern, in: text, caseInsensitive: true)))
    let move =
      RegexCache.containsMatch(moveENPattern, in: text, caseInsensitive: true)
      || (!isASCII && RegexCache.containsMatch(moveZHPattern, in: text, caseInsensitive: true))
    guard renameEN != nil || renameZH != nil || delete || done || move else { return nil }
    // Multiple actions and corrections are never collapsed into a single attached-item operation.
    if ChatRouting.hasMultipleActions(text) || ChatRouting.hasMaterialCorrection(text)
      || text.contains("然后")
      || RegexCache.containsMatch(
        #"\band\s+(?:delete|remove|move|rename|complete|mark)\b"#, in: text, caseInsensitive: true)
    {
      return AttachedItemEdit(target: nil, operation: nil, reason: "multiple actions")
    }
    let matches = items.filter { $0.id == attachedItemID }
    guard let id = attachedItemID, matches.count == 1, let item = matches.first else {
      return AttachedItemEdit(target: nil, operation: nil, reason: "attached item unavailable")
    }
    if let name = (renameEN ?? renameZH)?.first?.trimmingCharacters(in: .whitespacesAndNewlines),
      !name.isEmpty
    {
      return AttachedItemEdit(target: id, operation: .rename(name), reason: "ok")
    }
    if delete { return AttachedItemEdit(target: id, operation: .delete, reason: "ok") }
    if done {
      guard item.type == "task" else {
        return AttachedItemEdit(
          target: id, operation: nil, reason: "only reminders can be completed")
      }
      return AttachedItemEdit(target: id, operation: .done, reason: "ok")
    }
    guard let start = Editing.newStart(for: item, text: text, now: now, calendar: calendar) else {
      return AttachedItemEdit(target: id, operation: nil, reason: "no new time")
    }
    return AttachedItemEdit(target: id, operation: .move(start), reason: "ok")
  }
}
