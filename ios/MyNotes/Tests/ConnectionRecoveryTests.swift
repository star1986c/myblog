import Network
import XCTest
@testable import MyNotes
@testable import NotesCore

@MainActor
final class ConnectionRecoveryTests: XCTestCase {
  func testNetworkTransitionOnlyRequestsMeaningfulChecks() {
    let log = ConnectionDiagnostics(file: nil)
    XCTAssertFalse(log.pathChanged(.wifi))
    XCTAssertFalse(log.pathChanged(.wifi))
    XCTAssertTrue(log.pathChanged(.cellular))
    XCTAssertTrue(log.pathChanged(.wifi))
    XCTAssertFalse(log.pathChanged(.offline))
    XCTAssertTrue(log.pathChanged(.wifi))
    XCTAssertEqual(log.entries.count, 5)
  }

  func testRetentionAndReload() throws {
    let f = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: f) }
    let start = Date()
    let log = ConnectionDiagnostics(file: f, now: { start })
    log.record("测试")
    let reloaded = ConnectionDiagnostics(file: f, now: { start.addingTimeInterval(71 * 3600) })
    XCTAssertEqual(reloaded.entries.map(\.event), ["测试"])
    let expired = ConnectionDiagnostics(file: f, now: { start.addingTimeInterval(73 * 3600) })
    XCTAssertTrue(expired.entries.isEmpty)
    XCTAssertFalse(expired.storageError)
    let memory = ConnectionDiagnostics(file: nil)
    for i in 0...410 { memory.record(String(i)) }
    XCTAssertEqual(memory.entries.count, 400)
    XCTAssertEqual(memory.entries.first?.event, "11")
  }

  func testErrorLabelsNeverContainServerText() {
    let secret = "test-private-ticket"
    let api = NotesAPIError.server(status: 401, message: secret)
    XCTAssertFalse(MobileChatFailure.describe(api).contains(secret))
    XCTAssertTrue(MobileChatFailure.describe(api).contains("401"))
    XCTAssertTrue(MobileChatFailure.describe(URLError(.cannotFindHost)).contains("DNS"))
    XCTAssertTrue(MobileChatFailure.describe(URLError(.timedOut)).contains("超时"))
    XCTAssertTrue(MobileChatFailure.http(522).contains("Cloudflare"))
    let error = NSError(domain: "other", code: 1, userInfo: [NSLocalizedDescriptionKey:secret])
    XCTAssertFalse(MobileChatFailure.describe(error).contains(secret))
  }

  nonisolated func testSilentPeerTimeoutAndLateCallback() async {
    var late: (@Sendable (Error?) -> Void)?
    do {
      try await HermesChatClient.awaitSinglePingResult(timeout: .milliseconds(40)) { late = $0 }
      XCTFail("Expected timeout")
    } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
    late?(nil)
    late?(URLError(.cancelled))
  }

  func testIgnoreOldDisconnectAfterSuspendResume() async {
    let chat = HermesChatStore.preview()
    await chat.start()
    await chat.suspendTransport()
    await chat.recoverMobileConnection()
    await chat.handle(.ready(configurationGeneration: 1))
    await chat.handle(.disconnected(reason: "obsolete", configurationGeneration: 0))
    XCTAssertEqual(chat.connectionState, .connected)
    await chat.stop()
  }
}

private struct FixtureKeys: HermesChatKeyStoring {
  func loadKey(spaceID: String) -> String? { "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8" }
  func saveKey(_ key: String, spaceID: String) throws {}
  func removeKey(spaceID: String) throws {}
}

private final class DelayedTicket: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    if let url = request.url, url.path.hasSuffix("/profiles") {
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(#"{"profiles":[{"id":"recovery-test","label":"Test"}]}"#.utf8))
      client?.urlProtocolDidFinishLoading(self)
    } else {
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [self] in
        client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
      }
    }
  }
  override func stopLoading() {}
}

extension ConnectionRecoveryTests {
  func testForegroundWhileFetchingTicketAndSupersededTimeout() async throws {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [DelayedTicket.self]
    let session = URLSession(configuration: cfg)
    defer { session.invalidateAndCancel() }
    let api = NotesAPIClient(baseURL: URL(string: "https://fixture.invalid/")!, session: session)
    let store = HermesChatStore(api: api, keyStore: FixtureKeys(),
      defaults: UserDefaults(suiteName: UUID().uuidString)!)
    var events: [String] = []
    store.onConnectionEvent = { events.append($0) }
    let initial = Task { await store.start() }
    for _ in 0..<200 where store.connectionState != .connecting {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(store.connectionState, .connecting)
    await store.recoverMobileConnection()
    await store.reconnect()
    XCTAssertEqual(events.count, 1)
    await store.suspendTransport()
    await store.recoverMobileConnection()
    await initial.value
    XCTAssertEqual(events.filter { $0.contains("申请") }.count, 2)
    XCTAssertEqual(events.filter { $0.contains("超时") }.count, 1)
    guard case .disconnected(let reason) = store.connectionState else {
      return XCTFail("Expected only the new ticket's failure")
    }
    XCTAssertTrue(reason.contains("超时"))
    await store.stop()
  }
}

/// Leave the ticket pending until URLSession cancels it. No real network traffic.
private final class HeldTicket: URLProtocol, @unchecked Sendable {
  struct Stats {
    var profileTimeout: TimeInterval?
    var timeouts = [TimeInterval]()
    var cancellations = 0
  }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var state = [String: Stats]()
  static func stats(_ host: String) -> Stats { lock.withLock { state[host] ?? Stats() } }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url, let host = url.host else { return }
    if url.path.hasSuffix("/profiles") {
      Self.lock.withLock { Self.state[host, default: Stats()].profileTimeout = request.timeoutInterval }
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(#"{"profiles":[{"id":"recovery-test","label":"Test"}]}"#.utf8))
      client?.urlProtocolDidFinishLoading(self)
    } else {
      Self.lock.withLock { Self.state[host, default: Stats()].timeouts.append(request.timeoutInterval) }
    }
  }
  override func stopLoading() {
    guard let url = request.url, let host = url.host, url.path.hasSuffix("/multiplex-ticket") else { return }
    Self.lock.withLock { Self.state[host, default: Stats()].cancellations += 1 }
  }
}

extension ConnectionRecoveryTests {
  private func heldStore(_ host: String) -> HermesChatStore {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [HeldTicket.self]
    let api = NotesAPIClient(baseURL: URL(string: "https://\(host)/")!, session: URLSession(configuration: cfg))
    return HermesChatStore(api: api, keyStore: FixtureKeys(),
      defaults: UserDefaults(suiteName: UUID().uuidString)!)
  }

  private func waitUntil(_ seconds: Double = 2, _ ready: () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(seconds)
    while !ready(), .now < end { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertTrue(ready())
  }

  func testPathReplacementCancelsExactlyOnceAndOfflineWaits() async throws {
    let host = "path-change.invalid"
    let store = heldStore(host)
    var events: [String] = []
    store.onConnectionEvent = { events.append($0) }
    let initial = Task { await store.start() }
    try await waitUntil { HeldTicket.stats(host).timeouts.count == 1 }
    XCTAssertEqual(HeldTicket.stats(host).profileTimeout, 25)
    XCTAssertEqual(HeldTicket.stats(host).timeouts, [8])
    await store.mobilePathChanged(online: true)
    let replacement = Task { await store.recoverMobileConnection() }
    try await waitUntil { HeldTicket.stats(host).cancellations == 1 && HeldTicket.stats(host).timeouts.count == 2 }
    await store.recoverMobileConnection()
    XCTAssertEqual(HeldTicket.stats(host).timeouts, [8, 8])
    await store.mobilePathChanged(online: false)
    await store.recoverMobileConnection()
    try await waitUntil { HeldTicket.stats(host).cancellations == 2 }
    try await Task.sleep(for: .milliseconds(750))
    XCTAssertEqual(HeldTicket.stats(host).timeouts.count, 2)
    XCTAssertEqual(store.connectionState, .disconnected("网络不可用"))
    await store.mobilePathChanged(online: true)
    let restored = Task { await store.recoverMobileConnection() }
    try await waitUntil { HeldTicket.stats(host).timeouts.count == 3 }
    await store.suspendTransport()
    try await waitUntil { HeldTicket.stats(host).cancellations == 3 }
    await initial.value
    await replacement.value
    await restored.value
    XCTAssertFalse(events.contains { $0.contains("后重试") })
    await store.stop()
  }

  func testTicketDeadlineAndFastRetry() async throws {
    let host = "timeout.invalid"
    let store = heldStore(host)
    var events: [String] = []
    store.onConnectionEvent = { events.append($0) }
    let initial = Task { await store.start() }
    try await waitUntil { HeldTicket.stats(host).timeouts.count == 1 }
    let start = ContinuousClock.now
    try await waitUntil(10) { HeldTicket.stats(host).timeouts.count == 2 }
    let elapsed = start.duration(to: .now)
    XCTAssertGreaterThan(elapsed, .seconds(7.5))
    XCTAssertLessThan(elapsed, .seconds(9.8))
    XCTAssertEqual(events.filter { $0.contains("-1001") }.count, 1)
    XCTAssertEqual(events.filter { $0.contains("凭证耗时") }.count, 1)
    XCTAssertEqual(HeldTicket.stats(host).cancellations, 1)
    await store.stop()
    await initial.value
  }

  func testTimingLabelsAndBoundedBackoff() {
    let start = Date()
    XCTAssertEqual(MobileTicketMetrics.duration(start, start.addingTimeInterval(0.123)), "123ms")
    XCTAssertEqual(MobileTicketMetrics.duration(nil, nil), "—")
    XCTAssertEqual(MobileTicketMetrics.duration(start, nil), "未完成")
    XCTAssertEqual((0...7).map { HermesChatStore.mobileRetryDelay($0) }, [0.5, 2, 4, 8, 16, 32, 45, 45])
  }
}

private final class LocalChatTicket: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url else { return }
    let body = url.path.hasSuffix("/profiles")
      ? #"{"profiles":[{"id":"send-test","label":"Test"}]}"#
      : #"{"ticket":"fixture","spaceIds":["send-test"],"expiresInSeconds":60}"#
    client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
      httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

extension ConnectionRecoveryTests {
  func testSendAcrossMobileConnections() async throws {
    // Exercise the real handshake, encryption and outbound checks against loopback only.
    let params = NWParameters.tcp
    params.requiredInterfaceType = .loopback
    params.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
    let listener = try NWListener(using: params)
    let queue = DispatchQueue(label: "local-chat-test")
    listener.newConnectionHandler = { peer in
      peer.start(queue: queue)
      let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
      let context = NWConnection.ContentContext(identifier: "ready", metadata: [metadata])
      peer.send(content: Data(#"{"type":"ready","multiplex":true}"#.utf8), contentContext: context,
                isComplete: true, completion: .idempotent)
      Self.drain(peer)
    }
    listener.start(queue: queue)
    defer { listener.cancel() }
    try await waitUntil { (listener.port?.rawValue ?? 0) > 0 }
    let port = try XCTUnwrap(listener.port)
    let client = HermesChatClient(relayURL: URL(string: "ws://127.0.0.1:\(port.rawValue)/")!)
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [LocalChatTicket.self]
    let session = URLSession(configuration: cfg)
    defer { session.invalidateAndCancel() }
    let api = NotesAPIClient(baseURL: URL(string: "https://fixture.invalid/")!, session: session)
    let store = HermesChatStore(api: api, keyStore: FixtureKeys(), client: client,
      defaults: UserDefaults(suiteName: UUID().uuidString)!)
    await store.start()
    for step in 0...2 {
      if step == 1 { await store.mobilePathChanged(online: true) }
      if step == 2 { await store.suspendTransport() }
      if step > 0 { await store.recoverMobileConnection() }
      try await waitUntil { store.connectionState == .connected }
      do {
        _ = try await client.sendMessage(spaceID: "send-test", text: "stale",
          attachments: [], expectedConfigurationGeneration: -1)
        XCTFail("An obsolete connection must not send")
      } catch HermesChatStoreError.connectionChanged {}
      let sent = await store.send(text: "test-\(step)", spaceID: "send-test")
      XCTAssertTrue(sent, store.errorMessage ?? "send failed")
      let option = HermesChatInteractionOption(id: "yes", label: "Yes")
      let id = UUID().uuidString.lowercased()
      let prompt = HermesChatMessage(id: id, sender: "agent", sentAt: 1, sequence: 1, text: "Test",
        interaction: .init(id: id, kind: "choice", state: "pending", expiresAt: 0, options: [option]))
      await store.chooseInteractionOption(message: prompt, option: option, spaceID: "send-test")
      XCTAssertNil(store.errorMessage)
    }
    await store.stop()
  }

  private nonisolated static func drain(_ peer: NWConnection) {
    peer.receiveMessage { data, _, _, error in
      guard data != nil, error == nil else { peer.cancel(); return }
      drain(peer)
    }
  }
}
