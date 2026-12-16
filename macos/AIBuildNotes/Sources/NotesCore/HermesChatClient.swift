import Foundation

public struct HermesChatClientProfile: Sendable {
  public let spaceID: String
  public let crypto: HermesChatCrypto
  public let lastSequence: Int64
  public let resumeSinceMilliseconds: Int64?
  public let configurationGeneration: Int

  public init(
    spaceID: String,
    crypto: HermesChatCrypto,
    lastSequence: Int64,
    resumeSinceMilliseconds: Int64? = nil,
    configurationGeneration: Int
  ) {
    self.spaceID = spaceID
    self.crypto = crypto
    self.lastSequence = max(0, lastSequence)
    if let resumeSinceMilliseconds, resumeSinceMilliseconds > 0 {
      self.resumeSinceMilliseconds = resumeSinceMilliseconds
    } else {
      self.resumeSinceMilliseconds = nil
    }
    self.configurationGeneration = configurationGeneration
  }
}

public enum HermesChatClientEvent: Sendable {
  case ready(configurationGeneration: Int)
  case message(
    spaceID: String,
    message: HermesChatMessage,
    configurationGeneration: Int
  )
  case acknowledged(
    spaceID: String,
    messageID: String,
    sequence: Int64,
    configurationGeneration: Int
  )
  case replayPage(spaceID: String, transportGeneration: Int, configurationGeneration: Int)
  case resumed(
    spaceID: String,
    latestSequence: Int64,
    configurationGeneration: Int
  )
  case actionAcknowledged(
    spaceID: String,
    actionID: String,
    delivered: Bool,
    configurationGeneration: Int
  )
  case typing(
    spaceID: String,
    active: Bool,
    terminal: Bool,
    configurationGeneration: Int
  )
  case profileError(
    spaceID: String,
    reason: String,
    configurationGeneration: Int
  )
  case disconnected(reason: String, configurationGeneration: Int)
}

#if os(iOS)
/// Only controlled labels and numeric codes reach the mobile view and log.
public enum MobileChatFailure {
  public static func describe(_ error: Error) -> String {
    if let status = (error as? NotesAPIError)?.status {
      return http(status)
    }
    let e = error as NSError
    guard e.domain == NSURLErrorDomain else {
      return error is HermesChatCryptoError ? "消息校验失败" : "连接异常"
    }
    let label: String
    switch URLError.Code(rawValue: e.code) {
    case .cannotFindHost, .dnsLookupFailed: label = "DNS 解析失败"
    case .notConnectedToInternet, .dataNotAllowed: label = "网络不可用"
    case .cannotConnectToHost: label = "无法连接服务器"
    case .networkConnectionLost: label = "网络连接中断"
    case .timedOut: label = "连接超时"
    case .secureConnectionFailed, .serverCertificateUntrusted: label = "TLS 验证失败"
    case .cancelled: label = "连接取消"
    default: label = "网络异常"
    }
    return "\(label)（\(e.code)）"
  }

  static func http(_ status: Int) -> String {
    let label: String
    switch status {
    case 401: label = "登录或连接凭证失效"
    case 403: label = "访问被拒绝"
    case 429: label = "请求过于频繁"
    case 520...530: label = "Cloudflare 网关异常"
    case 500...599: label = "服务暂不可用"
    default: label = "服务器响应异常"
    }
    return "\(label)（HTTP \(status)）"
  }
}
#endif

public actor HermesChatClient {
  public static let productionRelayURL = URL(
    string: "wss://h.superstar1014.qzz.io/api/hermes-chat/ws"
  )!
  static let handshakeTimeoutMessage = "WebSocket 握手超时，正在自动重试。"

  public nonisolated let events: AsyncStream<HermesChatClientEvent>

  private let continuation: AsyncStream<HermesChatClientEvent>.Continuation
  private let relayURL: URL
  private let session: URLSession
  private let handshakeTimeout: Duration
  private var socket: URLSessionWebSocketTask?
  private var profiles: [String: ProfileState] = [:]
  private var receiveTask: Task<Void, Never>?
  private var pingTask: Task<Void, Never>?
  private var handshakeTask: Task<Void, Never>?
  private var generation = 0
  private var nextTypingOperation: UInt64 = 0
  private var typingOperations: [String: PendingTypingOperation] = [:]
  private var closing = false
  private var ready = false

  public init(
    relayURL: URL = productionRelayURL,
    session: URLSession? = nil,
    handshakeTimeout: Duration = .seconds(15)
  ) {
    self.relayURL = relayURL
    self.handshakeTimeout = handshakeTimeout
    if let session {
      self.session = session
    } else {
      let configuration = URLSessionConfiguration.default
      configuration.waitsForConnectivity = true
      configuration.timeoutIntervalForRequest = 30
      configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
      self.session = URLSession(configuration: configuration)
    }
    let stream = Self.makeEventStream()
    events = stream.stream
    continuation = stream.continuation
  }

  static func makeEventStream() -> (stream: AsyncStream<HermesChatClientEvent>, continuation: AsyncStream<HermesChatClientEvent>.Continuation) {
    // History pages are consumer-paced; live durable events must never be evicted.
    AsyncStream.makeStream(bufferingPolicy: .unbounded)
  }

  public func continueReplay(spaceID: String, transportGeneration: Int) async {
    guard generation == transportGeneration, !closing, profiles[spaceID] != nil else { return }
    do { try await sendResume(spaceID: spaceID) } catch {
      guard generation == transportGeneration, !closing else { return }
      continuation.yield(.disconnected(reason: Self.errorMessage(error),
        configurationGeneration: profiles[spaceID]?.configurationGeneration ?? -1))
    }
  }

  private func deliver(_ event: HermesChatClientEvent, spaceID: String, replayed: Bool = false) {
    if profiles[spaceID]?.delivery.enqueue(event, replayed: replayed) == true {
      continuation.yield(event)
    }
  }

  deinit {
    handshakeTask?.cancel()
    continuation.finish()
    socket?.cancel(with: .goingAway, reason: nil)
  }

  public func connect(
    ticket: HermesChatMultiplexTicket,
    profileConfigurations: [HermesChatClientProfile]
  ) {
    generation += 1
    let currentGeneration = generation
    closeCurrentSocket(reason: "macOS chat reconnecting")
    typingOperations = [:]
    let configured = Dictionary(
      uniqueKeysWithValues: profileConfigurations.map {
        (
          $0.spaceID,
          ProfileState(
            crypto: $0.crypto,
            lastSequence: $0.lastSequence,
            resumeSinceMilliseconds: $0.resumeSinceMilliseconds,
            configurationGeneration: $0.configurationGeneration
          )
        )
      }
    )
    let ticketSpaces = Set(ticket.spaceIds)
    guard !configured.isEmpty, Set(configured.keys) == ticketSpaces else {
      profiles = [:]
      closing = true
      continuation.yield(
        .disconnected(
          reason: "Hermes profile ticket 与本机密钥不匹配。",
          configurationGeneration: profileConfigurations.first?.configurationGeneration ?? -1
        )
      )
      return
    }

    profiles = configured
    closing = false
    ready = false
    var request = URLRequest(url: relayURL)
    request.timeoutInterval = 30
    request.setValue("Bearer \(ticket.ticket)", forHTTPHeaderField: "Authorization")
    request.setValue("client", forHTTPHeaderField: "X-Hermes-Role")
    request.setValue("multiplex", forHTTPHeaderField: "X-Hermes-Mode")
    #if os(iOS)
      request.setValue("My-Notes-iOS/0.1", forHTTPHeaderField: "User-Agent")
    #else
      request.setValue("My-Notes-macOS/1.16", forHTTPHeaderField: "User-Agent")
    #endif
    let task = session.webSocketTask(with: request)
    socket = task
    task.resume()
    receiveTask = Task { [weak self] in
      await self?.receiveLoop(socket: task, generation: currentGeneration)
    }
    pingTask = Task { [weak self] in
      await self?.pingLoop(socket: task, generation: currentGeneration)
    }
    handshakeTask = Self.makeHandshakeWatchdog(timeout: handshakeTimeout) { [weak self] in
      await self?.failHandshakeIfPending(socket: task, generation: currentGeneration)
    }
  }

  public func disconnect() {
    closing = true
    generation += 1
    closeCurrentSocket(reason: "macOS chat closed")
    typingOperations = [:]
    profiles = [:]
  }

  public func isConnected() -> Bool { ready && socket != nil && !closing }

  public func sendMessage(
    spaceID: String,
    text: String,
    attachments: [HermesChatAttachmentDescriptor],
    expectedConfigurationGeneration: Int
  ) async throws -> HermesChatMessage {
    let profile = try requireReadyProfile(spaceID)
    guard profile.configurationGeneration == expectedConfigurationGeneration else {
      throw HermesChatCryptoError.invalidKey
    }
    let id = UUID().uuidString.lowercased()
    let sentAt = Int64(Date().timeIntervalSince1970 * 1_000)
    let envelope = try profile.crypto.encryptMessageEnvelope(
      sender: "client",
      text: text,
      attachments: attachments,
      messageID: id,
      sentAt: sentAt
    )
    try await sendRouted(
      spaceID: spaceID,
      frame: try Self.outgoingMessageFrame(envelope)
    )
    return HermesChatMessage(
      id: id,
      sender: "client",
      sentAt: sentAt,
      sequence: 0,
      text: text,
      attachments: attachments
    )
  }

  public func sendInteractionAction(
    spaceID: String,
    promptID: String,
    optionID: String,
    messageID: String,
    expectedConfigurationGeneration: Int
  ) async throws -> String {
    let profile = try requireReadyProfile(spaceID)
    guard profile.configurationGeneration == expectedConfigurationGeneration else {
      throw HermesChatCryptoError.invalidKey
    }
    let id = messageID
    let envelope = try profile.crypto.encryptInteractionEnvelope(
      promptID: promptID,
      optionID: optionID,
      messageID: id,
      sentAt: Int64(Date().timeIntervalSince1970 * 1_000)
    )
    try await sendRouted(spaceID: spaceID, frame: [
      "v": 1,
      "type": "action",
      "message": try Self.jsonObject(envelope),
    ])
    return id
  }

  public func sendTyping(spaceID: String, active: Bool) async {
    guard ready, let profile = profiles[spaceID] else { return }
    if let pending = typingOperations[spaceID] {
      guard pending.active != active else { return }
    } else if profile.lastTypingActive == active {
      return
    }
    let sendGeneration = generation
    let configurationGeneration = profile.configurationGeneration
    nextTypingOperation &+= 1
    let typingOperation = nextTypingOperation
    typingOperations[spaceID] = PendingTypingOperation(id: typingOperation, active: active)
    do {
      try await sendRouted(spaceID: spaceID, frame: [
        "v": 1,
        "type": "typing",
        "active": active,
      ])
      guard sendGeneration == generation,
        typingOperations[spaceID]?.id == typingOperation,
        var current = profiles[spaceID],
        current.configurationGeneration == configurationGeneration
      else { return }
      typingOperations.removeValue(forKey: spaceID)
      current.lastTypingActive = active
      profiles[spaceID] = current
    } catch {
      guard sendGeneration == generation,
        typingOperations[spaceID]?.id == typingOperation,
        var current = profiles[spaceID],
        current.configurationGeneration == configurationGeneration
      else { return }
      typingOperations.removeValue(forKey: spaceID)
      current.lastTypingActive = nil
      profiles[spaceID] = current
      // Typing state is best-effort and must not interrupt message entry.
    }
  }

  private func receiveLoop(socket: URLSessionWebSocketTask, generation: Int) async {
    do {
      while !Task.isCancelled, generation == self.generation {
        let value = try await socket.receive()
        let data: Data
        switch value {
        case .data(let received): data = received
        case .string(let received): data = Data(received.utf8)
        @unknown default: continue
        }
        try await handleIncoming(data, generation: generation)
      }
    } catch {
      guard generation == self.generation, !closing else { return }
      handshakeTask?.cancel()
      handshakeTask = nil
      pingTask?.cancel()
      pingTask = nil
      ready = false
      self.socket = nil
      continuation.yield(
        .disconnected(
          reason: Self.receiveFailure(socket, error),
          configurationGeneration: profiles.values.first?.configurationGeneration ?? -1
        )
      )
    }
  }

  private static func receiveFailure(_ task: URLSessionWebSocketTask, _ error: Error) -> String {
    #if os(iOS)
    if let status = (task.response as? HTTPURLResponse)?.statusCode, status >= 400 {
      return MobileChatFailure.http(status)
    }
    if task.closeCode != .invalid { return "WebSocket 关闭（\(task.closeCode.rawValue)）" }
    #endif
    return errorMessage(error)
  }

  #if os(iOS)
  /// A nil result means the socket was replaced while the probe was in flight.
  func checkCurrentSocket() async -> Bool? {
    guard let current = socket, ready, !closing else { return false }
    let token = generation
    do {
      try await Self.sendPing(current)
      return token == generation && current === socket ? true : nil
    } catch {
      guard token == generation, current === socket else { return nil }
      return false
    }
  }
  #endif

  private func pingLoop(socket: URLSessionWebSocketTask, generation: Int) async {
    while !Task.isCancelled, generation == self.generation {
      do {
        try await Task.sleep(for: .seconds(25))
        guard generation == self.generation, !closing else { return }
        try await Self.sendPing(socket)
      } catch {
        if generation == self.generation, !closing {
          #if os(iOS)
          guard socket === self.socket else { return }
          let token = profiles.values.first?.configurationGeneration ?? -1
          self.generation += 1
          closeCurrentSocket(reason: "Heartbeat failed")
          continuation.yield(.disconnected(
            reason: "心跳失败 · " + MobileChatFailure.describe(error), configurationGeneration: token))
          #else
          socket.cancel(with: .goingAway, reason: nil)
          #endif
        }
        return
      }
    }
  }

  private func handleIncoming(_ data: Data, generation: Int) async throws {
    guard generation == self.generation,
      let frame = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let type = frame["type"] as? String
    else { throw HermesChatCryptoError.invalidMessage }

    if type == "ready" {
      guard frame["multiplex"] as? Bool == true else {
        throw HermesChatCryptoError.invalidMessage
      }
      for spaceID in profiles.keys.sorted() {
        guard generation == self.generation, !closing else { return }
        try await sendResume(spaceID: spaceID)
        guard generation == self.generation, !closing else { return }
      }
      handshakeTask?.cancel()
      handshakeTask = nil
      ready = true
      continuation.yield(
        .ready(configurationGeneration: profiles.values.first?.configurationGeneration ?? -1)
      )
      return
    }
    if type == "pong" { return }
    guard let spaceID = frame["spaceId"] as? String, profiles[spaceID] != nil else {
      throw HermesChatCryptoError.invalidMessage
    }

    switch type {
    case "message", "edit":
      guard let rawEnvelope = frame["message"] else {
        throw HermesChatCryptoError.invalidMessage
      }
      let envelopeData = try JSONSerialization.data(withJSONObject: rawEnvelope)
      let envelope = try JSONDecoder().decode(HermesChatMessageEnvelope.self, from: envelopeData)
      let sequence = Self.int64(frame["seq"]) ?? 0
      var profile = try requireProfile(spaceID)
      let message = try profile.crypto.decryptMessageEnvelope(envelope, sequence: sequence)
      if type == "edit" {
        guard let target = Self.int64(frame["targetSeq"]),
          let final = frame["final"] as? Bool,
          message.replaceSequence == target,
          message.finalUpdate == final
        else { throw HermesChatCryptoError.invalidMessage }
      }
      profile.replayCursor.receive(sequence: sequence, replayed: frame["replayed"] as? Bool == true)
      if sequence > 0 {
        profile.lastSequence = max(profile.lastSequence, sequence)
        profiles[spaceID] = profile
      }
      deliver(
        .message(
          spaceID: spaceID,
          message: message,
          configurationGeneration: profile.configurationGeneration
        ), spaceID: spaceID, replayed: frame["replayed"] as? Bool == true
      )
    case "resume_complete":
      if frame["hasMore"] as? Bool == true {
        continuation.yield(.replayPage(spaceID: spaceID, transportGeneration: generation,
          configurationGeneration: profiles[spaceID]?.configurationGeneration ?? -1))
      } else {
        let latestSequence = max(0, Self.int64(frame["latestSeq"]) ?? 0)
        let configurationGeneration = profiles[spaceID]?.configurationGeneration ?? -1
        var deferred: [HermesChatClientEvent] = []
        if var profile = profiles[spaceID] {
          deferred = profile.delivery.complete()
          profile.lastSequence = max(profile.lastSequence, latestSequence)
          profile.resumeSinceMilliseconds = nil
          profiles[spaceID] = profile
        }
        continuation.yield(
          .resumed(
            spaceID: spaceID,
            latestSequence: latestSequence,
            configurationGeneration: configurationGeneration
          )
        )
        for event in deferred { continuation.yield(event) }
      }
    case "ack":
      let durable = frame["durable"] as? Bool ?? true
      let id = frame["id"] as? String ?? ""
      if durable {
        let sequence = Self.int64(frame["seq"]) ?? 0
        if sequence > 0, var profile = profiles[spaceID] {
          profile.lastSequence = max(profile.lastSequence, sequence)
          profiles[spaceID] = profile
        }
        deliver(
          .acknowledged(
            spaceID: spaceID,
            messageID: id,
            sequence: sequence,
            configurationGeneration: profiles[spaceID]?.configurationGeneration ?? -1
          ), spaceID: spaceID
        )
      } else {
        continuation.yield(
          .actionAcknowledged(
            spaceID: spaceID,
            actionID: id,
            delivered: frame["delivered"] as? Bool ?? false,
            configurationGeneration: profiles[spaceID]?.configurationGeneration ?? -1
          )
        )
      }
    case "typing":
      if frame["sender"] as? String == "agent" {
        let active = frame["active"] as? Bool ?? false
        let terminal = !active && (frame["terminal"] as? Bool ?? true)
        continuation.yield(
          .typing(
            spaceID: spaceID,
            active: active,
            terminal: terminal,
            configurationGeneration: profiles[spaceID]?.configurationGeneration ?? -1
          )
        )
      }
    case "error":
      continuation.yield(
        .profileError(
          spaceID: spaceID,
          reason: frame["message"] as? String ?? "Cloudflare 拒绝了聊天消息。",
          configurationGeneration: profiles[spaceID]?.configurationGeneration ?? -1
        )
      )
    default:
      throw HermesChatCryptoError.invalidMessage
    }
  }

  private func sendResume(spaceID: String) async throws {
    let profile = try requireProfile(spaceID)
    try await sendRouted(
      spaceID: spaceID,
      frame: Self.resumeFrame(
        afterSequence: profile.replayCursor.sequence,
        sinceMilliseconds: profile.resumeSinceMilliseconds
      )
    )
  }

  static func resumeFrame(
    afterSequence: Int64,
    sinceMilliseconds: Int64? = nil
  ) -> [String: Any] {
    var frame: [String: Any] = [
      "v": 1,
      "type": "resume",
      "afterSeq": max(0, afterSequence),
    ]
    if let sinceMilliseconds, sinceMilliseconds > 0 {
      frame["since"] = sinceMilliseconds
    }
    return frame
  }

  private func sendRouted(spaceID: String, frame: [String: Any]) async throws {
    guard let socket, !closing else { throw URLError(.notConnectedToInternet) }
    var routed = frame
    routed["spaceId"] = spaceID
    let data = try JSONSerialization.data(withJSONObject: routed)
    guard let text = String(data: data, encoding: .utf8) else {
      throw HermesChatCryptoError.invalidMessage
    }
    try await socket.send(.string(text))
  }

  private func requireReadyProfile(_ spaceID: String) throws -> ProfileState {
    guard ready, socket != nil, !closing else { throw URLError(.notConnectedToInternet) }
    return try requireProfile(spaceID)
  }

  private func requireProfile(_ spaceID: String) throws -> ProfileState {
    guard let profile = profiles[spaceID] else { throw HermesChatCryptoError.invalidKey }
    return profile
  }

  private func closeCurrentSocket(reason: String) {
    receiveTask?.cancel()
    pingTask?.cancel()
    handshakeTask?.cancel()
    receiveTask = nil
    pingTask = nil
    handshakeTask = nil
    ready = false
    let old = socket
    socket = nil
    old?.cancel(with: .normalClosure, reason: Data(reason.utf8))
  }

  private func failHandshakeIfPending(
    socket candidate: URLSessionWebSocketTask,
    generation attemptGeneration: Int
  ) {
    guard attemptGeneration == generation, !closing, !ready,
      let currentSocket = socket, currentSocket === candidate
    else { return }
    generation += 1
    receiveTask?.cancel()
    pingTask?.cancel()
    receiveTask = nil
    pingTask = nil
    handshakeTask = nil
    ready = false
    socket = nil
    currentSocket.cancel(
      with: .goingAway,
      reason: Data("macOS chat handshake timed out".utf8)
    )
    continuation.yield(
      .disconnected(
        reason: Self.handshakeTimeoutMessage,
        configurationGeneration: profiles.values.first?.configurationGeneration ?? -1
      )
    )
  }

  private static func jsonObject<T: Encodable>(_ value: T) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
  }

  static func outgoingMessageFrame(
    _ envelope: HermesChatMessageEnvelope
  ) throws -> [String: Any] {
    guard let frame = try jsonObject(envelope) as? [String: Any] else {
      throw HermesChatCryptoError.invalidMessage
    }
    return frame
  }

  private static func int64(_ value: Any?) -> Int64? {
    if let value = value as? Int64 { return value }
    if let value = value as? Int { return Int64(value) }
    if let value = value as? NSNumber { return value.int64Value }
    return nil
  }

  private static func sendPing(_ socket: URLSessionWebSocketTask) async throws {
    try await awaitSinglePingResult { completion in
      socket.sendPing(pongReceiveHandler: completion)
    }
  }

  /// URLSession may deliver a late ping callback while a WebSocket is being
  /// cancelled or replaced. Treat the callback as one-shot so that a duplicate
  /// delegate delivery cannot resume a checked continuation twice and crash the
  /// process.
  static func awaitSinglePingResult(
    timeout: Duration = .seconds(6),
    _ start: (@escaping @Sendable (Error?) -> Void) -> Void
  ) async throws {
    try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Void, Error>) in
      let completion = PingCompletionGate(continuation: continuation)
      #if os(iOS)
      let watchdog = Task {
        do { try await Task.sleep(for: timeout) } catch { return }
        completion.resume(error: URLError(.timedOut))
      }
      #endif
      start { error in
        #if os(iOS)
        watchdog.cancel()
        #endif
        completion.resume(error: error)
      }
    }
  }

  static func makeHandshakeWatchdog(
    timeout: Duration,
    onTimeout: @escaping @Sendable () async -> Void
  ) -> Task<Void, Never> {
    Task {
      do {
        try await Task.sleep(for: timeout)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      await onTimeout()
    }
  }

  private static func errorMessage(_ error: Error) -> String {
    #if os(iOS)
    return MobileChatFailure.describe(error)
    #else
    if let localized = error as? LocalizedError, let message = localized.errorDescription {
      return message
    }
    let value = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? "Hermes WebSocket 已断开。" : value
    #endif
  }

  private struct ProfileState: Sendable {
    let crypto: HermesChatCrypto
    let configurationGeneration: Int
    var lastSequence: Int64
    var delivery = HermesChatReplayDelivery()
    var replayCursor: HermesChatReplayCursor
    var lastTypingActive: Bool?
    var resumeSinceMilliseconds: Int64?

    init(
      crypto: HermesChatCrypto,
      lastSequence: Int64,
      resumeSinceMilliseconds: Int64?,
      configurationGeneration: Int
    ) {
      self.crypto = crypto
      self.configurationGeneration = configurationGeneration
      self.lastSequence = max(0, lastSequence)
      self.replayCursor = HermesChatReplayCursor(sequence: lastSequence)
      self.resumeSinceMilliseconds = resumeSinceMilliseconds
    }
  }

  private struct PendingTypingOperation: Sendable {
    let id: UInt64
    let active: Bool
  }

  private final class PingCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(continuation: CheckedContinuation<Void, Error>) {
      self.continuation = continuation
    }

    func resume(error: Error?) {
      lock.lock()
      guard let continuation else {
        lock.unlock()
        return
      }
      self.continuation = nil
      lock.unlock()

      if let error {
        continuation.resume(throwing: error)
      } else {
        continuation.resume()
      }
    }
  }
}
