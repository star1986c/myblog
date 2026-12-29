import Foundation
import NotesCore

/// Keep paging independent of how many selectable rows the Mac has measured so far.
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

  func rowsForLayout(minimumCount: Int) -> ArraySlice<HermesChatMessage> {
    if minimumCount >= 16 { return visibleMessages.suffix(minimumCount) }
    let initial = HermesChatMessageWindow.pageCount(
      in: visibleMessages.suffix(16), budget: 10_000, contextBudget: 2_000
    )
    return visibleMessages.suffix(max(initial, minimumCount))
  }

  func nextLayoutCount(after count: Int) -> Int {
    let earlier = visibleMessages.dropLast(count).suffix(12)
    return count + HermesChatMessageWindow.pageCount(in: earlier, budget: 8_000)
  }
}

/// Keep the same text in view when earlier rows are inserted above the reader.
struct HermesTimelineViewport: Equatable, Sendable {
  let contentHeight: CGFloat
  let scrollRange: CGFloat
  let distanceToBottom: CGFloat?

  init(contentHeight: CGFloat, viewport: CGRect, hasEarlierRows: Bool) {
    self.contentHeight = contentHeight
    scrollRange = max(0, contentHeight - viewport.height)
    // Ignore ordinary scrolling until there is less than a screen of history above us.
    distanceToBottom = hasEarlierRows && viewport.minY < viewport.height * 0.65
      ? max(0, scrollRange - max(0, viewport.minY)) : nil
  }

  func anchorY(preserving distance: CGFloat) -> CGFloat {
    // Aligning the same fraction of the stack and clip view scrolls by fraction × range.
    scrollRange > 0 ? max(0, 1 - distance / scrollRange) : 1
  }
}
