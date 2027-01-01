import Foundation

/// The agent's final words, checked by code (docs/engineering/ai-agent-architecture.md §1.4 step 5):
/// the model may never say that something was added, moved, deleted or done. Only code says that,
/// from what was really written (`receipt`, owner decision 2026-11-02: clear requests are applied
/// right after the reply, with Undo). Every fixed string the agent path shows lives here, in the
/// language of the user's message.
public enum AgentReply {
  public static func isChinese(_ text: String) -> Bool {
    guard !text.allSatisfy(\.isASCII) else { return false }
    return RegexCache.containsMatch(#"\p{Han}"#, in: text)
  }

  private static let englishClaims: [String] = [
    // English: "I've added", "has been moved", "Done!", "successfully scheduled" …
    #"(?i)\b(i'?ve|i have|i|we'?ve|has been|have been|was|were|is now|are now|successfully|all set,? i)\s+(just\s+)?(added|created|moved|deleted|removed|scheduled|rescheduled|set|updated|changed|completed|cancell?ed|saved|marked)\b"#,
    #"(?i)^\s*(done|all done|all set)\b"#,
    #"(?i)\b(it'?s|they'?re|that'?s)\s+(been\s+)?(added|moved|deleted|removed|scheduled|done|saved|set)\b"#,
  ]

  private static let chineseClaims: [String] = [
    // Chinese: "已添加", "已经帮你改到", "设置好了", "搞定" …
    #"已(经)?(为你|帮你|给你|替你)?(添加|加上|加好|新建|创建|建好|设置|设好|设定|移动|挪|改|修改|更新|删除|删掉|取消|标记|标为|保存|记下|提醒你)"#,
    #"(添加|设置|设|改|删|建|安排|加)(好|完)了"#,
    #"已(经)?(为你|帮你|给你|替你)?把"#,
    #"搞定|办好了|弄好了"#,
  ]

  /// Whether the text claims a write happened.
  public static func claimsDone(_ text: String) -> Bool {
    if englishClaims.contains(where: { RegexCache.containsMatch($0, in: text) }) { return true }
    guard !text.allSatisfy(\.isASCII) else { return false }
    return chineseClaims.contains(where: { RegexCache.containsMatch($0, in: text) })
  }

  /// The reply to show: the model's own words unless they claim a write, or there are none.
  public static func finalize(_ model: String, cards: Int, chinese: Bool) -> String {
    let text = model.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty || claimsDone(text) {
      return cards > 0 ? cardsReady(cards, chinese: chinese) : nothingChanged(chinese: chinese)
    }
    return text
  }

  public static func cardsReady(_ n: Int, chinese: Bool) -> String {
    if chinese {
      return n == 1 ? "这张卡片需要你确认后才会生效。" : "这 \(n) 张卡片需要你确认后才会生效。"
    }
    return n == 1
      ? "This card awaits your tap; nothing changes until then."
      : "These \(n) cards await your tap; nothing changes until then."
  }

  /// What was really written this turn, from the cards' own results (never from the model's words).
  public struct Receipt: Equatable, Sendable {
    /// `label(kind:title:chinese:)` of each item that was created.
    public var added: [String] = []
    /// Labels of existing items that were changed (moved, renamed, completed, deleted, tidied).
    public var changed: [String] = []
    /// Titles whose save failed; their draft stays on the card to retry.
    public var failed: [String] = []
    /// Cards that still need the user's tap (`cardsReady`).
    public var waiting = 0

    public init(
      added: [String] = [], changed: [String] = [], failed: [String] = [], waiting: Int = 0
    ) {
      self.added = added
      self.changed = changed
      self.failed = failed
      self.waiting = waiting
    }

    public var isEmpty: Bool {
      added.isEmpty && changed.isEmpty && failed.isEmpty && waiting == 0
    }
  }

  /// "闹钟“绝对不能吃饭”", "the alarm “Gym”".
  public static func label(kind: ActionPolicy.Kind, title: String, chinese: Bool) -> String {
    let name: String
    switch kind {
    case .reminder: name = chinese ? "提醒" : "the reminder"
    case .event: name = chinese ? "事件" : "the event"
    case .alarm: name = chinese ? "闹钟" : "the alarm"
    case .list: name = chinese ? "列表" : "the list"
    }
    guard !title.isEmpty else { return name }
    return chinese ? "\(name)“\(title)”" : "\(name) “\(title)”"
  }

  /// Past tense for what was done, with Undo; never "tap Add" next to something already added.
  public static func receipt(_ r: Receipt, chinese zh: Bool) -> String {
    var parts: [String] = []
    let sep = zh ? "、" : ", "
    if !r.added.isEmpty {
      parts.append(
        zh
          ? "已添加" + r.added.joined(separator: sep) + "。"
          : "Added " + r.added.joined(separator: sep) + ".")
    }
    if !r.changed.isEmpty {
      parts.append(
        zh
          ? "已修改" + r.changed.joined(separator: sep) + "。"
          : "Changed " + r.changed.joined(separator: sep) + ".")
    }
    if !r.added.isEmpty || !r.changed.isEmpty {
      parts.append(zh ? "不需要的话点撤销。" : "Undo is on the card, should you change your mind.")
    }
    for title in r.failed {
      parts.append(
        zh
          ? "“\(title)”没有保存成功，草稿还在卡片上，可以重试。"
          : "I was unable to save “\(title)”; the draft remains on its card to try again.")
    }
    if r.waiting > 0 { parts.append(cardsReady(r.waiting, chinese: zh)) }
    return parts.joined(separator: zh ? "" : " ")
  }

  public static func nothingChanged(chinese: Bool) -> String {
    chinese ? "没有改动任何内容。" : "Nothing was changed."
  }

  public static func stoppedEarly(chinese: Bool) -> String {
    chinese ? "还没做完，先停在这里。" : "I was unable to finish this in time."
  }

  public static func unfinished(cards: Int, chinese: Bool) -> String {
    let head = stoppedEarly(chinese: chinese)
    guard cards > 0 else {
      return head + (chinese ? " 请换个说法再试一次。" : " Please try again, or put it another way.")
    }
    return head + " " + cardsReady(cards, chinese: chinese)
  }

  /// The model could not be reached (offline, signed out, quota) and the rules weren't sure either:
  /// the draft goes back to the composer (§4.7 #3).
  public static func unavailable(
    _ error: ModelClientError?, previewFirst: Bool = false, chinese: Bool
  ) -> String {
    let rest: String
    if previewFirst {
      rest =
        chinese
        ? "你的草稿还在输入框里；说清楚的提醒、事件和闹钟仍会按规则备好卡片，等你确认，整理逾期也能用。"
        : "Your draft is still in the box; clear reminders, events and alarms still get a card from the rules for you to confirm, and Tidy overdue still works."
    } else {
      rest =
        chinese
        ? "你的草稿还在输入框里；说清楚的提醒、事件和闹钟仍会按规则直接添加，整理逾期也能用。"
        : "Your draft is still in the box; clear reminders, events and alarms are still added by the rules, and Tidy overdue still works."
    }
    let questions =
      chinese
      ? "也可以问某天或这周还有哪些提醒、日程和闹钟。"
      : " You can also ask which reminders, events and alarms a day or this week has."
    let tail = rest + questions
    switch error {
    case .unavailable?:
      return (chinese ? "需要登录 Luna AI 才能用 AI。" : "Sign in to Luna AI to use AI. ") + tail
    case .quota("service_budget_exhausted")?:
      return (chinese ? "AI 服务预算已用完。" : "The AI service budget has been reached. ") + tail
    default:
      return (chinese ? "AI 暂时不可用。" : "AI is unavailable right now. ") + tail
    }
  }

  public static func offlineModelNeedsMemory(chinese: Bool) -> String {
    chinese
      ? "离线模型没能启动：iPhone 可用内存不足，关掉几个 App 再试。"
      : "The offline model couldn’t start: not enough free memory. Close a few apps and try again."
  }

  /// The lead-in when the rules read the request because the AI can't run (§4.7 #3).
  public static func localRules(_ error: ModelClientError?, chinese: Bool) -> String {
    let why: String
    switch error {
    case .unavailable?: why = chinese ? "未登录 Luna AI" : "Not signed in to Luna AI"
    default: why = chinese ? "AI 暂时不可用" : "AI is unavailable"
    }
    return chinese ? "\(why)，这是按规则读出的。" : "\(why), so the rules read this."
  }
}
