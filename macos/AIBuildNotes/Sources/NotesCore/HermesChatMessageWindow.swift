
/// Bound initial layout by text volume as well as row count. Keep whole messages,
/// including an oversized newest message, and let explicit paging reach all history.
public enum HermesChatMessageWindow {
  public static let pageSize = 40
  public static let initialTextBudget = 16_000

  public static func visibleCount(in messages: [HermesChatMessage], limit: Int) -> Int {
    let initialCount = pageCount(in: messages.suffix(pageSize), budget: initialTextBudget)
    return min(messages.count, initialCount + max(0, limit - pageSize))
  }

  /// Count a contiguous suffix. The newest message always fits, even on its own.
  package static func pageCount(
    in candidates: ArraySlice<HermesChatMessage>, budget: Int, contextBudget: Int = 0
  ) -> Int {
    var count = 0
    var remaining = budget
    for message in candidates.reversed() {
      remaining -= message.text.utf8.count + message.attachments.count * 1_000
      // Stop scanning as soon as this message exhausts the layout budget.
      if remaining >= 0 {
        for byte in message.text.utf8 where byte == 10 {
          remaining -= 80
          if remaining < 0 { break }
        }
      }
      if count == 0 {
        // A very long reply can still leave room for the question that prompted it.
        if contextBudget > 0 { remaining = max(remaining, contextBudget) }
      } else if remaining < 0 {
        break
      }
      count += 1
    }
    return count
  }
}
