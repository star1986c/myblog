import NotesCore

/// The Mac measures all visible rows eagerly so selectable text keeps its real height.
struct HermesMessageWindow {
  static let pageSize = 80
  private static let initialBudget = 48_000

  private let messages: [HermesChatMessage]
  let visibleMessages: ArraySlice<HermesChatMessage>
  var totalCount: Int { messages.count }
  var hiddenCount: Int { totalCount - visibleMessages.count }

  init(_ messages: [HermesChatMessage], expandedCount: Int = 0) {
    self.messages = messages
    let initial = expandedCount >= Self.pageSize ? 0 : HermesChatMessageWindow.pageCount(
      in: messages.suffix(Self.pageSize), budget: Self.initialBudget, contextBudget: 4_000
    )
    // Streaming edits must not shrink a page the reader explicitly opened.
    visibleMessages = messages.suffix(max(initial, expandedCount))
  }

  func countAfterLoadingEarlier() -> Int {
    let earlier = messages.prefix(hiddenCount).suffix(Self.pageSize)
    let count = HermesChatMessageWindow.pageCount(in: earlier, budget: Self.initialBudget * 2)
    // Keep the former 40-row step for dense reports, and load up to 80 lighter rows.
    return min(totalCount, visibleMessages.count + max(40, count))
  }
}
