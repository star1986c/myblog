import SwiftUI
import Network
import NotesCore

enum MobileNetwork: String {
  case offline = "无可用网络", wifi = "Wi-Fi", cellular = "蜂窝网络", wired = "有线网络", other = "其他网络"

  init(_ path: NWPath) {
    if path.status != .satisfied { self = .offline }
    else if path.usesInterfaceType(.wifi) { self = .wifi }
    else if path.usesInterfaceType(.cellular) { self = .cellular }
    else if path.usesInterfaceType(.wiredEthernet) { self = .wired }
    else { self = .other }
  }

  func needsCheck(after previous: Self?) -> Bool {
    previous != nil && previous != self && self != .offline
  }
}

@MainActor
final class ConnectionDiagnostics: ObservableObject {
  struct Entry: Codable, Identifiable {
    let id: UUID
    let date: Date
    let network: String
    let event: String
  }
  @Published private(set) var entries: [Entry] = []
  @Published private(set) var network: MobileNetwork?
  @Published private(set) var storageError = false
  private let file: URL?
  private let now: () -> Date

  init(file: URL?, now: @escaping () -> Date = Date.init) {
    self.file = file
    self.now = now
    if let file, let data = try? Data(contentsOf: file),
       let stored = try? JSONDecoder().decode([Entry].self, from: data) {
      entries = stored
      trim()
    }
  }

  func pathChanged(_ next: MobileNetwork) -> Bool {
    let previous = network
    guard previous != next else { return false }
    network = next
    record(previous == nil ? "当前网络" : "网络变化")
    return next.needsCheck(after: previous)
  }

  func record(_ event: String) {
    entries.append(Entry(id: UUID(), date: now(), network: network?.rawValue ?? "检测中", event: event))
    trim(alwaysSave: true)
  }

  func trim(alwaysSave: Bool = false) {
    let before = entries.count
    let cutoff = now().addingTimeInterval(-72 * 3600)
    entries.removeAll { $0.date < cutoff }
    if entries.count > 400 { entries.removeFirst(entries.count - 400) }
    guard let file, alwaysSave || entries.count != before else { return }
    do {
      try JSONEncoder().encode(entries).write(to: file, options: [.atomic, .completeFileProtection])
      storageError = false
    } catch { storageError = true }
  }
}

struct ConnectionDiagnosticsView: View {
  @ObservedObject var log: ConnectionDiagnostics
  @EnvironmentObject private var chat: HermesChatStore
  var body: some View {
    List {
      Section {
        LabeledContent("网络", value: log.network?.rawValue ?? "检测中")
        LabeledContent("聊天连接", value: status)
        Button("重新连接") { Task { await chat.reconnect() } }
          .disabled(chat.connectionState == .connecting || chat.configuredProfileIDs.isEmpty)
      } footer: {
        Text("仅在本机保留最近 3 天的记录，最多 400 条。仅记录网络类型、连接状态和耗时，不含聊天内容、账号或密钥。复用连接时可能跳过 DNS、TCP 和 TLS，“—” 表示没有该阶段数据。")
      }
      if log.storageError {
        Text("暂时无法保存到本机，部分记录仅在本次运行中可见。").foregroundStyle(.orange)
      }
      Section("最近记录") {
        if log.entries.isEmpty { Text("暂无连接记录").foregroundStyle(.secondary) }
        ForEach(log.entries.reversed()) { item in
          VStack(alignment: .leading, spacing: 5) {
            Text(item.event).font(.subheadline)
            HStack {
              Text(item.date, format: .dateTime.month().day().hour().minute().second()).monospacedDigit()
              Spacer()
              Text(item.network)
            }.font(.caption).foregroundStyle(.secondary)
          }.textSelection(.enabled)
        }
      }
    }
    .navigationTitle("连接诊断")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear { log.trim() }
  }

  private var status: String {
    switch chat.connectionState {
    case .idle: "尚未连接"
    case .connecting: "正在连接"
    case .connected: "已连接"
    case .disconnected(let reason): reason
    }
  }
}
