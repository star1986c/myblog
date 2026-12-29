import Foundation
import NotesCore
import Testing

@testable import AIBuildNotes

struct HermesMessageWindowTests {
  private func messages(_ texts: [String]) -> [HermesChatMessage] {
    texts.enumerated().map { index, text in
      HermesChatMessage(id: "\(index)", sender: "agent", sentAt: Int64(index), sequence: Int64(index + 1), text: text)
    }
  }

  @Test func shortMessagesPageByEightyAndKeepTheLastPartialPage() {
    #expect(HermesMessageWindow([]).visibleMessages.isEmpty)
    let history = messages(Array(repeating: "短消息", count: 181))
    let first = HermesMessageWindow(history)
    #expect(first.visibleMessages.count == 80)
    #expect(first.visibleMessages.first?.id == "101")
    #expect(first.hiddenCount == 101)
    let second = HermesMessageWindow(history, expandedCount: first.countAfterLoadingEarlier())
    #expect(second.visibleMessages.count == 160)
    #expect(second.hiddenCount == 21)
    let last = HermesMessageWindow(history, expandedCount: second.countAfterLoadingEarlier())
    #expect(last.visibleMessages.elementsEqual(history))
    #expect(last.hiddenCount == 0)
    #expect(last.countAfterLoadingEarlier() == 181)
  }

  @Test func reportsBoundLayoutAndAllHistoryRemainsReachable() {
    let report = String(repeating: "报告内容\n", count: 200)
    let history = messages(Array(repeating: report, count: 100) + ["latest"])
    var window = HermesMessageWindow(history)
    #expect(window.visibleMessages.count == 3)
    #expect(window.visibleMessages.last?.text == "latest")
    for expected in [43, 83, 101] {
      window = HermesMessageWindow(history, expandedCount: window.countAfterLoadingEarlier())
      #expect(window.visibleMessages.elementsEqual(history.suffix(expected)))
    }
    #expect(HermesMessageWindow(history).visibleMessages.count == 3)
  }

  @Test func oversizedNewestMessageKeepsShortContextWithoutIncludingAnotherHugeReport() {
    let text = String(repeating: "长文👩🏽‍💻\n", count: 10_000)
    let history = messages([text, "刚才的结论是什么？", text])
    let window = HermesMessageWindow(history)
    #expect(window.visibleMessages.elementsEqual(history.suffix(2)))
    #expect(window.countAfterLoadingEarlier() == 3)
  }

  @Test func attachmentsAndUtf8AreIncludedInTheLayoutBudget() {
    var history = messages(Array(repeating: String(repeating: "字", count: 200), count: 100))
    #expect(HermesMessageWindow(history).visibleMessages.count == 80)
    for i in history.indices {
      history[i].attachments = [
        HermesChatAttachmentDescriptor(id: "\(i)", name: "a.png", contentType: "image/png", plaintextBytes: 20)
      ]
    }
    let window = HermesMessageWindow(history)
    #expect(window.visibleMessages.count == 30)
    #expect(window.countAfterLoadingEarlier() == 90)
  }

  @Test func streamingReplyDoesNotCollapseExplicitlyOpenedHistory() {
    var history = messages(Array(repeating: "short", count: 220))
    let expanded = HermesMessageWindow(history).countAfterLoadingEarlier()
    history[219].text = String(repeating: "- 正在更新\n", count: 900)
    let window = HermesMessageWindow(history, expandedCount: expanded)
    #expect(window.visibleMessages.elementsEqual(history.suffix(160)))
    #expect(window.visibleMessages.last?.text == history.last?.text)
  }

  @Test func measuredRowsGrowToTheOriginalPageWithoutSkippingMessages() {
    for text in ["短消息", String(repeating: "- 列表\n", count: 24)] {
      let history = messages(Array(repeating: text, count: 150))
      let page = HermesMessageWindow(history)
      var rows = page.rowsForLayout(minimumCount: 0)
      #expect(rows.count < page.visibleMessages.count)
      #expect(rows.count <= 16)
      #expect(rows.last == history.last)
      while rows.count < page.visibleMessages.count {
        let next = page.nextLayoutCount(after: rows.count)
        guard next > rows.count else {
          Issue.record("Loading earlier rows stopped before reaching the page boundary")
          return
        }
        #expect(next - rows.count <= 12)
        rows = page.rowsForLayout(minimumCount: next)
        #expect(rows.elementsEqual(history.suffix(next)))
      }
      #expect(rows.elementsEqual(page.visibleMessages))
    }
  }

  @Test func initialLayoutAlwaysReachesAnOversizedPreviousMessage() {
    let report = String(repeating: "- 详情\n", count: 240)
    let history = messages(["前文", report, "最新"])
    let page = HermesMessageWindow(history)
    #expect(page.rowsForLayout(minimumCount: 0).count == 1)
    #expect(page.nextLayoutCount(after: 1) == 2)
    #expect(page.rowsForLayout(minimumCount: 2).first?.text == report)
    #expect(page.nextLayoutCount(after: 2) == 3)
    #expect(HermesMessageWindow([]).rowsForLayout(minimumCount: 0).isEmpty)
  }

  @Test func prependingRowsPreservesReadingDistanceAndFillsTallViewports() throws {
    let old = HermesTimelineViewport(
      contentHeight: 1_300, viewport: CGRect(x: 0, y: 120, width: 520, height: 600), hasEarlierRows: true
    )
    let distance = try #require(old.distanceToBottom)
    #expect(distance == 580)
    let more = HermesTimelineViewport(
      contentHeight: 2_400, viewport: CGRect(x: 0, y: 1_220, width: 520, height: 600), hasEarlierRows: true
    )
    #expect(more.distanceToBottom == nil)
    #expect(abs(more.anchorY(preserving: distance) * more.scrollRange - 1_220) < 0.001)
    let tall = CGRect(x: 0, y: 0, width: 520, height: 1_600)
    #expect(HermesTimelineViewport(contentHeight: 120, viewport: tall, hasEarlierRows: true).distanceToBottom == 0)
    #expect(HermesTimelineViewport(contentHeight: 120, viewport: tall, hasEarlierRows: false).distanceToBottom == nil)
  }

  @Test func sharedPhoneWindowKeepsOriginalDefaults() {
    let short = messages(Array(repeating: "short", count: 120))
    #expect(HermesChatMessageWindow.visibleCount(in: short, limit: 40) == 40)
    #expect(HermesChatMessageWindow.visibleCount(in: short, limit: 80) == 80)
    let long = String(repeating: "报告内容\n", count: 200)
    let history = messages(Array(repeating: long, count: 100) + ["latest"])
    #expect(HermesChatMessageWindow.visibleCount(in: history, limit: 40) == 1)
    #expect(HermesChatMessageWindow.visibleCount(in: history, limit: 80) == 41)
    #expect(HermesChatMessageWindow.visibleCount(in: messages(["old", long]), limit: 40) == 1)
  }
}
