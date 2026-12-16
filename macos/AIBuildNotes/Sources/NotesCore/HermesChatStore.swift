import Combine
import Foundation

@MainActor
public final class HermesChatStore: ObservableObject {
  @Published public private(set) var profiles: [HermesChatProfile] = []
  @Published public var selectedProfileID: String?
  @Published public private(set) var connectionState: HermesChatConnectionState = .idle
  @Published public private(set) var messagesByProfile: [String: [HermesChatMessage]] = [:]
  @Published public private(set) var unreadByProfile: [String: Int] = [:]
  @Published public private(set) var typingProfiles: Set<String> = []
  @Published public private(set) var awaitingProfiles: Set<String> = []
  @Published public private(set) var configuredProfileIDs: Set<String> = []
  @Published public private(set) var isRefreshing = false
  @Published public private(set) var isRefreshingMessages = false
  @Published public private(set) var isSending = false
  @Published public private(set) var errorMessage: String?
  @Published public private(set) var retentionDays: Int
  @Published public private(set) var refreshLookbackDays: Int

  public nonisolated static let refreshLookbackOptions = [1, 2, 3, 7, 14, 30, 90]

  private let api: NotesAPIClient
  private let keyStore: any HermesChatKeyStoring
  private let client: HermesChatClient
  private let attachmentCache: HermesChatAttachmentCache
  private let defaults: UserDefaults
  private let previewsOnly: Bool
  private let typingTimeout: Duration
  private var cryptos: [String: HermesChatCrypto] = [:]
  private var histories: [String: HermesChatHistoryStore] = [:]
  private var lastSequences: [String: Int64] = [:]
  private var localProfileIDs = Set<String>()
  private var pendingMessagesByProfile: [String: [PendingIncomingMessage]] = [:]
  private var eventTask: Task<Void, Never>?
  private var reconnectTask: Task<Void, Never>?
  private var messageFlushTask: Task<Void, Never>?
  private var awaitingTasks: [String: Task<Void, Never>] = [:]
  private var awaitingGenerations: [String: UInt64] = [:]
  private var nextAwaitingGeneration: UInt64 = 0
  private var actionAwaitingGenerations: [String: PendingActionAwaiting] = [:]
  private var typingTasks: [String: Task<Void, Never>] = [:]
  private var typingGenerations: [String: UInt64] = [:]
  private var nextTypingGeneration: UInt64 = 0
  private var started = false
  private var applicationActive = true
  public private(set) var isTransportSuspended = false
  private var reconnectAttempt = 0
  private var configurationGeneration = 0
  // Chat history belongs to a configuration. A replacement socket gets a
  // separate epoch so its predecessor cannot invalidate a newer handshake.
  #if os(iOS)
  private var mobileEpoch = 0
  private var mobileOnline = true
  private var ticketTask: Task<HermesChatMultiplexTicket, Error>?
  private var ticketDeadline: Task<Void, Never>?
  private var activeMetrics: MobileTicketMetrics?
  private var pendingMobileSync: [String: Int64] = [:]
  private var healthProbeEpoch: Int?
  public var onConnectionEvent: ((String) -> Void)?
  private var acceptedEpoch: Int { mobileEpoch }
  #else
  private var acceptedEpoch: Int { configurationGeneration }
  #endif
  private var recentRefreshProfileID: String?
  private var openingSync = HermesChatOpeningSync()

  public init(
    api: NotesAPIClient = NotesAPIClient(),
    keyStore: any HermesChatKeyStoring = HermesChatKeychain(),
    client: HermesChatClient = HermesChatClient(),
    attachmentCache: HermesChatAttachmentCache = HermesChatAttachmentCache(),
    defaults: UserDefaults = .standard,
    previewsOnly: Bool = false,
    typingTimeout: Duration = .seconds(6)
  ) {
    self.api = api
    self.keyStore = keyStore
    self.client = client
    self.attachmentCache = attachmentCache
    self.defaults = defaults
    self.previewsOnly = previewsOnly
    self.typingTimeout = typingTimeout
    let stored = defaults.object(forKey: "hermes_chat_retention_days_v1") as? Int ?? 30
    retentionDays = [0, 7, 30, 90].contains(stored) ? stored : 30
    let storedLookback = defaults.object(forKey: "hermes_chat_refresh_days_v1") as? Int ?? 2
    refreshLookbackDays = Self.normalizedRefreshLookbackDays(storedLookback)
  }

  #if DEBUG
    public static func preview() -> HermesChatStore {
      let suite = UserDefaults(suiteName: "hermes-chat-preview-\(UUID().uuidString)") ?? .standard
      let store = HermesChatStore(
        api: NotesAPIClient(baseURL: URL(string: "http://127.0.0.1:9/")!),
        keyStore: PreviewHermesKeyStore(),
        defaults: suite,
        previewsOnly: true
      )
      store.profiles = [
        HermesChatProfile(id: "primary", label: "Hermes 主助手"),
        HermesChatProfile(id: "personal", label: "Hermes 个人助手"),
      ]
      store.selectedProfileID = "primary"
      store.configuredProfileIDs = ["primary", "personal"]
      store.connectionState = .connected
      store.messagesByProfile = [
        "primary": [
          HermesChatMessage(
            id: "preview-client",
            sender: "client",
            sentAt: 1_787_100_000_000,
            sequence: 1,
            text: "/status"
          ),
          HermesChatMessage(
            id: "preview-agent",
            sender: "agent",
            sentAt: 1_787_100_001_000,
            sequence: 2,
            text: "## Gateway online\n\n- WebSocket 已连接\n- Android 与 Mac 正在同步\n\n```bash\nhermes status\n```"
          ),
        ],
        "personal": [
          HermesChatMessage(
            id: "preview-personal",
            sender: "agent",
            sentAt: 1_787_099_000_000,
            sequence: 1,
            text: "个人助手已就绪。"
          )
        ],
      ]
      store.unreadByProfile = ["personal": 1]
      return store
    }
  #endif

  deinit {
    #if os(iOS)
    ticketDeadline?.cancel()
    ticketTask?.cancel()
    #endif
    eventTask?.cancel()
    reconnectTask?.cancel()
    for task in awaitingTasks.values { task.cancel() }
    for task in typingTasks.values { task.cancel() }
  }

  public var selectedProfile: HermesChatProfile? {
    guard let selectedProfileID else { return nil }
    return profiles.first { $0.id == selectedProfileID }
  }

  public var selectedMessages: [HermesChatMessage] {
    guard let selectedProfileID else { return [] }
    return messagesByProfile[selectedProfileID] ?? []
  }

  public var totalUnread: Int { unreadByProfile.values.reduce(0, +) }

  public func messages(spaceID: String) -> [HermesChatMessage] {
    messagesByProfile[spaceID] ?? []
  }

  public func unreadCount(spaceID: String) -> Int { unreadByProfile[spaceID] ?? 0 }

  public func lastMessage(spaceID: String) -> HermesChatMessage? {
    messagesByProfile[spaceID]?.last
  }

  public func isConfigured(spaceID: String) -> Bool {
    configuredProfileIDs.contains(spaceID)
  }

  public func start() async {
    if previewsOnly {
      started = true
      return
    }
    guard !started else { return }
    started = true
    openingSync = HermesChatOpeningSync()
    eventTask = Task { [weak self, client] in
      for await event in client.events {
        guard !Task.isCancelled else { return }
        await self?.handle(event)
      }
    }
    await refreshProfiles()
  }

  public func stop() async {
    started = false
    #if os(iOS)
    retireMobileAttempt()
    #endif
    configurationGeneration += 1
    clearTyping()
    cancelScheduledReconnect()
    eventTask?.cancel()
    eventTask = nil
    messageFlushTask?.cancel()
    messageFlushTask = nil
    await flushPendingMessages()
    for task in awaitingTasks.values { task.cancel() }
    awaitingTasks = [:]
    awaitingGenerations = [:]
    actionAwaitingGenerations = [:]
    await client.disconnect()
    connectionState = .idle
    messagesByProfile = [:]
    unreadByProfile = [:]
    awaitingProfiles = []
    configuredProfileIDs = []
    cryptos = [:]
    histories = [:]
    lastSequences = [:]
    localProfileIDs = []
    isRefreshingMessages = false
    recentRefreshProfileID = nil
  }

  public func refreshProfiles() async {
    guard started, !isRefreshing else { return }
    isRefreshing = true
    defer { isRefreshing = false }
    do {
      let remote = try await api.hermesChatProfiles()
      profiles = try Self.validate(profiles: remote)
      cacheProfiles(profiles)
      errorMessage = nil
    } catch {
      let cached = cachedProfiles()
      if !cached.isEmpty {
        profiles = cached
      } else {
        errorMessage = Self.message(error)
      }
    }
    if selectedProfileID == nil || !profiles.contains(where: { $0.id == selectedProfileID }) {
      selectedProfileID = profiles.first?.id
    }
    let refreshedProfileIDs = Set(profiles.map(\.id))
    if refreshedProfileIDs != localProfileIDs {
      await configureLocalProfilesAndConnect()
    }
  }

  @discardableResult
  public func saveKey(_ encodedKey: String, spaceID: String) async -> Bool {
    do {
      _ = try HermesChatCrypto(encodedKey: encodedKey)
      try keyStore.saveKey(
        encodedKey.trimmingCharacters(in: .whitespacesAndNewlines),
        spaceID: spaceID
      )
      cancelAwaiting(spaceID)
      errorMessage = nil
      await configureLocalProfilesAndConnect()
      return true
    } catch {
      errorMessage = Self.message(error)
      return false
    }
  }

  public func removeKey(spaceID: String) async {
    do {
      if let history = histories[spaceID] { await history.removeLocalSnapshot() }
      await attachmentCache.clear(spaceID: spaceID)
      try keyStore.removeKey(spaceID: spaceID)
      cancelAwaiting(spaceID)
      configuredProfileIDs.remove(spaceID)
      cryptos.removeValue(forKey: spaceID)
      histories.removeValue(forKey: spaceID)
      lastSequences.removeValue(forKey: spaceID)
      messagesByProfile[spaceID] = []
      unreadByProfile[spaceID] = 0
      await configureLocalProfilesAndConnect()
    } catch {
      errorMessage = Self.message(error)
    }
  }

  public func selectProfile(_ spaceID: String?) {
    if selectedProfileID != spaceID { selectedProfileID = spaceID }
    if let spaceID, unreadCount(spaceID: spaceID) > 0 { unreadByProfile[spaceID] = 0 }
  }

  public func setApplicationActive(_ active: Bool) {
    applicationActive = active
    if active, let selectedProfileID { unreadByProfile[selectedProfileID] = 0 }
  }

  /// iOS suspends sockets in the background. Preserve history/checkpoints while
  /// explicitly cancelling transport work; macOS callers keep their current behavior.
  public func suspendTransport() async {
    isTransportSuspended = true
    applicationActive = false
    cancelScheduledReconnect()
    clearTyping()
    isRefreshingMessages = false
    recentRefreshProfileID = nil
    // Flush accepted events before invalidating their generation. Otherwise the
    // in-memory resume cursor could skip a message never written to history.
    await flushPendingMessages()
    guard isTransportSuspended else { return }
    #if os(iOS)
    retireMobileAttempt()
    #endif
    configurationGeneration += 1
    await client.disconnect()
    if isTransportSuspended { connectionState = .idle }
  }

  #if os(iOS)
  private func retireMobileAttempt() {
    mobileEpoch += 1
    ticketDeadline?.cancel()
    ticketDeadline = nil
    ticketTask?.cancel()
    ticketTask = nil
    activeMetrics = nil
    pendingMobileSync = [:]
  }

  /// Only real path changes invalidate a live attempt. Repeated foreground events coalesce.
  public func mobilePathChanged(online: Bool) async {
    mobileOnline = online
    guard started, !previewsOnly, !isTransportSuspended else { return }
    let sync = pendingMobileSync
    if let metrics = activeMetrics {
      onConnectionEvent?("切换网络，取消旧请求 · " + metrics.summary())
    }
    retireMobileAttempt()
    pendingMobileSync = sync
    cancelScheduledReconnect()
    reconnectAttempt = 0
    clearTyping()
    connectionState = !online && !configuredProfileIDs.isEmpty ? .disconnected("网络不可用") : .idle
    await client.disconnect()
  }

  private func requestMobileTicket(_ ids: [String], epoch: Int) async throws -> HermesChatMultiplexTicket {
    let metrics = MobileTicketMetrics()
    activeMetrics = metrics
    let task = Task { [api] in
      try Task.checkCancellation()
      return try await api.hermesChatMultiplexTicket(spaceIDs: ids, metrics: metrics)
    }
    ticketTask = task
    // URLRequest.timeoutInterval is an inactivity limit. Cap the entire attempt too,
    // including a possible wait for a shared session refresh.
    ticketDeadline = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(MobileTicketMetrics.timeout)) } catch { return }
      guard let self, self.mobileEpoch == epoch, self.ticketTask != nil else { return }
      let ended = ContinuousClock.now
      self.retireMobileAttempt()
      self.handleDisconnect(reason: "连接凭证 · " + MobileChatFailure.describe(URLError(.timedOut)))
      // URLSession can deliver final phase metrics just after task cancellation.
      let retiredEpoch = self.mobileEpoch
      Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(150))
        guard let self, self.mobileEpoch == retiredEpoch else { return }
        self.onConnectionEvent?(metrics.summary(ended: ended))
      }
    }
    defer {
      if mobileEpoch == epoch {
        ticketDeadline?.cancel()
        ticketDeadline = nil
        ticketTask = nil
        activeMetrics = nil
        onConnectionEvent?(metrics.summary())
      }
    }
    return try await task.value
  }

  public func recoverMobileConnection() async {
    isTransportSuspended = false
    guard started, !previewsOnly, mobileOnline, !configuredProfileIDs.isEmpty else { return }
    let epoch = mobileEpoch
    guard connectionState != .connecting, healthProbeEpoch != epoch else { return }
    if connectionState == .connected {
      healthProbeEpoch = epoch
      defer { if healthProbeEpoch == epoch { healthProbeEpoch = nil } }
      let healthy = await client.checkCurrentSocket()
      guard epoch == mobileEpoch, !isTransportSuspended, started,
            connectionState == .connected, let healthy else { return }
      onConnectionEvent?(healthy ? "前台连接检查通过" : "连接检查失败，重新连接")
      if healthy { return }
    }
    await reconnect()
  }
  #endif

  public func resumeTransport() async {
    isTransportSuspended = false
    await reconnect()
  }

  public func reconnect() async {
    #if os(iOS)
    guard mobileOnline, connectionState != .connecting else { return }
    #endif
    cancelScheduledReconnect()
    reconnectAttempt = 0
    #if os(iOS)
    await connectConfiguredProfiles(recentSyncSinceByProfile: pendingMobileSync)
    #else
    await connectConfiguredProfiles()
    #endif
  }

  public func refreshRecentMessages(days: Int? = nil, spaceID requestedSpaceID: String? = nil) async {
    let requestedDays = Self.normalizedRefreshLookbackDays(days ?? refreshLookbackDays)
    guard !isRefreshingMessages,
      let spaceID = requestedSpaceID ?? selectedProfileID,
      configuredProfileIDs.contains(spaceID)
    else { return }
    let now = Int64(Date().timeIntervalSince1970 * 1_000)
    let since = max(1, now - Int64(requestedDays) * 86_400_000)
    refreshLookbackDays = requestedDays
    defaults.set(requestedDays, forKey: "hermes_chat_refresh_days_v1")
    recentRefreshProfileID = spaceID
    isRefreshingMessages = true
    cancelScheduledReconnect()
    reconnectAttempt = 0
    await connectConfiguredProfiles(recentSyncSinceByProfile: [spaceID: since])
  }

  public func send(
    text: String,
    fileURLs: [URL] = [],
    spaceID requestedSpaceID: String? = nil
  ) async -> Bool {
    guard let spaceID = requestedSpaceID ?? selectedProfileID,
      let crypto = cryptos[spaceID],
      !isSending
    else {
      errorMessage = "请先为当前 Hermes profile 配置聊天密钥。"
      return false
    }
    let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalized.isEmpty || !fileURLs.isEmpty else { return false }
    guard fileURLs.count <= 8 else {
      errorMessage = "一条消息最多发送 8 个附件。"
      return false
    }

    isSending = true
    defer { isSending = false }
    // Keep the key/history generation stable across uploads. The client checks
    // the socket epoch assigned at connect time, which can change independently.
    let sendConfigurationGeneration = configurationGeneration
    var awaitingGeneration: UInt64?
    do {
      var descriptors: [HermesChatAttachmentDescriptor] = []
      for url in fileURLs {
        guard HermesChatAttachmentPolicy.kind(filename: url.lastPathComponent) != nil else {
          throw HermesChatStoreError.unsupportedAttachment(url.lastPathComponent)
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize,
          size > 0, size <= HermesChatCrypto.maximumAttachmentBytes
        else { throw HermesChatStoreError.invalidAttachmentSize }
        let plaintext = try Data(contentsOf: url, options: [.mappedIfSafe])
        let encrypted = try crypto.encryptAttachment(
          plaintext,
          contentType: HermesChatAttachmentPolicy.contentType(for: url),
          filename: url.lastPathComponent
        )
        try await api.uploadHermesChatAttachment(
          spaceID: spaceID,
          attachmentID: encrypted.descriptor.id,
          ciphertext: encrypted.ciphertext
        )
        await attachmentCache.store(
          encrypted.ciphertext,
          for: encrypted.descriptor,
          spaceID: spaceID
        )
        descriptors.append(encrypted.descriptor)
      }

      guard sendConfigurationGeneration == configurationGeneration else {
        throw HermesChatStoreError.configurationChanged
      }
      awaitingGeneration = markAwaiting(spaceID)
      let message = try await client.sendMessage(
        spaceID: spaceID,
        text: normalized,
        attachments: descriptors,
        expectedConfigurationGeneration: acceptedEpoch
      )
      guard sendConfigurationGeneration == configurationGeneration else {
        throw HermesChatStoreError.configurationChanged
      }
      apply(message, spaceID: spaceID, countUnread: false)
      if let history = histories[spaceID] {
        _ = await history.record(message)
      }
      await client.sendTyping(spaceID: spaceID, active: false)
      return true
    } catch {
      if let awaitingGeneration {
        cancelAwaiting(spaceID, generation: awaitingGeneration)
      }
      errorMessage = Self.message(error)
      return false
    }
  }

  public func sendTyping(active: Bool) async {
    guard let selectedProfileID else { return }
    await client.sendTyping(spaceID: selectedProfileID, active: active)
  }

  public func chooseInteractionOption(
    message: HermesChatMessage,
    option: HermesChatInteractionOption,
    spaceID requestedSpaceID: String? = nil
  ) async {
    guard let spaceID = requestedSpaceID ?? selectedProfileID, let interaction = message.interaction,
      interaction.state == "pending", !option.disabled
    else { return }
    let now = Int64(Date().timeIntervalSince1970 * 1_000)
    guard interaction.isPending(at: now) else {
      errorMessage = "此操作已过期，请重新发送指令。"
      return
    }
    let actionID = UUID().uuidString.lowercased()
    let actionConfigurationGeneration = configurationGeneration
    let awaitingGeneration = markAwaiting(spaceID)
    registerAwaitingAction(actionID, spaceID: spaceID, generation: awaitingGeneration)
    do {
      _ = try await client.sendInteractionAction(
        spaceID: spaceID,
        promptID: interaction.id,
        optionID: option.id,
        messageID: actionID,
        expectedConfigurationGeneration: acceptedEpoch
      )
      guard actionConfigurationGeneration == configurationGeneration else {
        actionAwaitingGenerations.removeValue(forKey: actionID)
        cancelAwaiting(spaceID, generation: awaitingGeneration)
        return
      }
    } catch {
      actionAwaitingGenerations.removeValue(forKey: actionID)
      cancelAwaiting(spaceID, generation: awaitingGeneration)
      errorMessage = Self.message(error)
    }
  }

  public func attachmentData(
    _ descriptor: HermesChatAttachmentDescriptor,
    spaceID: String
  ) async throws -> Data {
    guard !descriptor.isPrivateR2 else { throw HermesChatCryptoError.invalidAttachment }
    guard let crypto = cryptos[spaceID] else { throw HermesChatCryptoError.invalidKey }
    let ciphertext: Data
    if let cached = await attachmentCache.data(for: descriptor, spaceID: spaceID) {
      ciphertext = cached
    } else {
      ciphertext = try await api.downloadHermesChatAttachment(
        spaceID: spaceID,
        attachmentID: descriptor.id
      )
      await attachmentCache.store(ciphertext, for: descriptor, spaceID: spaceID)
    }
    return try crypto.decryptAttachment(ciphertext, descriptor: descriptor)
  }

  public func attachmentFile(
    _ descriptor: HermesChatAttachmentDescriptor,
    spaceID: String
  ) async throws -> URL {
    if !descriptor.isPrivateR2 {
      return try Self.writeTemporaryAttachment(
        try await attachmentData(descriptor, spaceID: spaceID),
        descriptor: descriptor,
        spaceID: spaceID
      )
    }
    if let cached = await attachmentCache.privateFile(for: descriptor, spaceID: spaceID) {
      return cached
    }
    let ticket = try await api.hermesChatDirectDownloadTicket(
      spaceID: spaceID,
      attachmentID: descriptor.id
    )
    guard ticket.attachmentId == descriptor.id,
      ticket.storage == HermesChatCrypto.privateAttachmentStorage,
      ticket.plaintextBytes == descriptor.plaintextBytes,
      ticket.sha256 == descriptor.sha256
    else { throw HermesChatCryptoError.invalidAttachment }
    let staging = FileManager.default.temporaryDirectory
      .appendingPathComponent("MyNotes-Hermes-Downloads", isDirectory: true)
      .appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: false)
    _ = try await api.downloadHermesChatDirectAttachment(ticket: ticket, to: staging)
    return try await attachmentCache.storePrivateDownloadedFile(
      staging,
      for: descriptor,
      spaceID: spaceID
    )
  }

  public func deleteMessages(_ messages: [HermesChatMessage], spaceID: String) async -> Bool {
    let confirmed = messages.filter { $0.sequence > 0 }
    guard !confirmed.isEmpty, confirmed.count <= 100 else {
      errorMessage = "只能删除 1 到 100 条已同步消息。"
      return false
    }
    let ids = confirmed.map(\.id)
    let descriptors = confirmed.flatMap(\.attachments)
    do {
      _ = try await api.deleteHermesChatMessages(
        spaceID: spaceID,
        messageIDs: ids,
        attachmentIDs: descriptors.map(\.id)
      )
      let idSet = Set(ids)
      messagesByProfile[spaceID]?.removeAll { idSet.contains($0.id) }
      if let history = histories[spaceID] { _ = await history.deleteMessages(ids: idSet) }
      for descriptor in descriptors {
        await attachmentCache.remove(descriptor: descriptor, spaceID: spaceID)
      }
      return true
    } catch {
      errorMessage = Self.message(error)
      return false
    }
  }

  public func purgeProfile(spaceID: String) async -> Bool {
    do {
      _ = try await api.purgeHermesChat(spaceID: spaceID)
      messagesByProfile[spaceID] = []
      unreadByProfile[spaceID] = 0
      if let history = histories[spaceID] { _ = await history.clearMessages() }
      await attachmentCache.clear(spaceID: spaceID)
      return true
    } catch {
      errorMessage = Self.message(error)
      return false
    }
  }

  public func setRetentionDays(_ days: Int) async {
    guard [0, 7, 30, 90].contains(days) else { return }
    retentionDays = days
    defaults.set(days, forKey: "hermes_chat_retention_days_v1")
    for (spaceID, history) in histories {
      let snapshot = await history.loadAndCleanup(retentionDays: days)
      messagesByProfile[spaceID] = snapshot.messages
      lastSequences[spaceID] = snapshot.lastSequence
      await attachmentCache.cleanup(spaceID: spaceID, retentionDays: days)
    }
  }

  public func clearError() { errorMessage = nil }

  private func configureLocalProfilesAndConnect() async {
    clearTyping()
    cancelScheduledReconnect()
    #if os(iOS)
    retireMobileAttempt()
    #endif
    configurationGeneration += 1
    let generation = configurationGeneration
    await client.disconnect()
    guard generation == configurationGeneration else { return }
    var nextCryptos: [String: HermesChatCrypto] = [:]
    var nextHistories: [String: HermesChatHistoryStore] = [:]
    var nextMessages = messagesByProfile
    var nextSequences: [String: Int64] = [:]
    var configured = Set<String>()

    for profile in profiles {
      guard let encodedKey = keyStore.loadKey(spaceID: profile.id) else {
        nextMessages[profile.id] = []
        continue
      }
      do {
        let crypto = try HermesChatCrypto(encodedKey: encodedKey)
        let history = try HermesChatHistoryStore(spaceID: profile.id, crypto: crypto)
        let snapshot = await history.loadAndCleanup(retentionDays: retentionDays)
        await attachmentCache.cleanup(spaceID: profile.id, retentionDays: retentionDays)
        guard generation == configurationGeneration else { return }
        nextCryptos[profile.id] = crypto
        nextHistories[profile.id] = history
        nextMessages[profile.id] = snapshot.messages
        nextSequences[profile.id] = snapshot.lastSequence
        configured.insert(profile.id)
      } catch {
        errorMessage = "\(profile.label)：\(Self.message(error))"
      }
    }
    guard generation == configurationGeneration else { return }
    cryptos = nextCryptos
    histories = nextHistories
    messagesByProfile = nextMessages.filter { id, _ in profiles.contains { $0.id == id } }
    lastSequences = nextSequences
    configuredProfileIDs = configured
    localProfileIDs = Set(profiles.map(\.id))
    await connectConfiguredProfiles()
  }

  private func connectConfiguredProfiles(
    recentSyncSinceByProfile: [String: Int64] = [:]
  ) async {
    guard !isTransportSuspended, !previewsOnly else { return }
    clearTyping()
    let generation = configurationGeneration
    guard started, !configuredProfileIDs.isEmpty else {
      await client.disconnect()
      connectionState = .idle
      return
    }
    #if os(iOS)
    retireMobileAttempt()
    pendingMobileSync = recentSyncSinceByProfile
    guard mobileOnline else {
      connectionState = .disconnected("网络不可用")
      return
    }
    onConnectionEvent?("申请聊天连接凭证")
    #endif
    let epoch = acceptedEpoch
    connectionState = .connecting
    do {
      let ids = profiles.map(\.id).filter(configuredProfileIDs.contains)
      #if os(iOS)
      let ticket = try await requestMobileTicket(ids, epoch: epoch)
      #else
      let ticket = try await api.hermesChatMultiplexTicket(spaceIDs: ids)
      #endif
      guard generation == configurationGeneration, epoch == acceptedEpoch, !isTransportSuspended, started else { return }
      let configurations = try ids.map { id in
        guard let crypto = cryptos[id] else { throw HermesChatCryptoError.invalidKey }
        let recentSince = recentSyncSinceByProfile[id] ?? openingSync.sinceMilliseconds(spaceID: id, lastSequence: lastSequences[id] ?? 0)
        return HermesChatClientProfile(
          spaceID: id,
          crypto: crypto,
          lastSequence: recentSince == nil ? (lastSequences[id] ?? 0) : 0,
          resumeSinceMilliseconds: recentSince,
          configurationGeneration: epoch
        )
      }
      #if os(iOS)
      onConnectionEvent?("开始 WebSocket 握手")
      #endif
      await client.connect(ticket: ticket, profileConfigurations: configurations)
    } catch {
      guard generation == configurationGeneration, epoch == acceptedEpoch else { return }
      #if os(iOS)
      handleDisconnect(reason: "连接凭证 · " + MobileChatFailure.describe(error))
      #else
      handleDisconnect(reason: Self.message(error))
      #endif
    }
  }

  func handle(_ event: HermesChatClientEvent) async {
    guard started, !isTransportSuspended else { return }
    switch event {
    case .ready(let eventGeneration):
      guard eventGeneration == acceptedEpoch else { return }
      #if os(iOS)
      cancelScheduledReconnect()
      pendingMobileSync = [:]
      onConnectionEvent?("聊天已连接")
      #endif
      reconnectAttempt = 0
      connectionState = .connected
    case .message(let spaceID, let message, let eventGeneration):
      guard eventGeneration == acceptedEpoch else { return }
      lastSequences[spaceID] = max(lastSequences[spaceID] ?? 0, message.sequence)
      let countUnread = message.isAgent && message.replaceSequence == 0
        && (!applicationActive || selectedProfileID != spaceID)
      queue(
        message,
        spaceID: spaceID,
        countUnread: countUnread,
        configurationGeneration: configurationGeneration
      )
      if message.isAgent {
        cancelAwaiting(spaceID)
        cancelTyping(spaceID)
      }
    case .acknowledged(let spaceID, let messageID, let sequence, let eventGeneration):
      guard eventGeneration == acceptedEpoch else { return }
      if let index = messagesByProfile[spaceID]?.firstIndex(where: { $0.id == messageID }) {
        messagesByProfile[spaceID]?[index].sequence = sequence
      }
      lastSequences[spaceID] = max(lastSequences[spaceID] ?? 0, sequence)
      if let history = histories[spaceID] {
        _ = await history.acknowledge(messageID: messageID, sequence: sequence)
      }
    case .replayPage(let spaceID, let transportGeneration, let eventGeneration):
      guard eventGeneration == acceptedEpoch else { return }
      messageFlushTask?.cancel()
      messageFlushTask = nil
      await flushPendingMessages()
      guard eventGeneration == acceptedEpoch, !isTransportSuspended else { return }
      await client.continueReplay(spaceID: spaceID, transportGeneration: transportGeneration)
    case .resumed(let spaceID, let latestSequence, let eventGeneration):
      guard eventGeneration == acceptedEpoch else { return }
      messageFlushTask?.cancel()
      messageFlushTask = nil
      await flushPendingMessages()
      guard eventGeneration == acceptedEpoch else { return }
      lastSequences[spaceID] = max(lastSequences[spaceID] ?? 0, latestSequence)
      if let history = histories[spaceID] {
        _ = await history.advanceCheckpoint(to: latestSequence)
      }
      guard eventGeneration == acceptedEpoch else { return }
      if recentRefreshProfileID == spaceID {
        recentRefreshProfileID = nil
        isRefreshingMessages = false
      }
      openingSync.complete(spaceID: spaceID)
    case .actionAcknowledged(
      let spaceID,
      let actionID,
      let delivered,
      let eventGeneration
    ):
      guard eventGeneration == acceptedEpoch else { return }
      let pending = actionAwaitingGenerations.removeValue(forKey: actionID)
      if !delivered, let pending, pending.spaceID == spaceID,
        cancelAwaiting(spaceID, generation: pending.generation)
      {
        cancelTyping(spaceID)
        errorMessage = "Hermes Agent 当前未连接，操作没有执行。"
      }
    case .typing(let spaceID, let active, let terminal, let eventGeneration):
      guard eventGeneration == acceptedEpoch else { return }
      if active {
        markTyping(spaceID)
      } else {
        cancelTyping(spaceID)
        if terminal { cancelAwaiting(spaceID) }
      }
    case .profileError(_, let reason, let eventGeneration):
      guard eventGeneration == acceptedEpoch else { return }
      errorMessage = reason
    case .disconnected(let reason, let eventGeneration):
      guard eventGeneration == acceptedEpoch else { return }
      handleDisconnect(reason: reason)
    }
  }

  private func apply(
    _ incoming: HermesChatMessage,
    spaceID: String,
    countUnread: Bool
  ) {
    applyBatch(
      [
        PendingIncomingMessage(
          message: incoming,
          countUnread: countUnread,
          configurationGeneration: configurationGeneration
        )
      ],
      spaceID: spaceID
    )
  }

  private func queue(
    _ message: HermesChatMessage,
    spaceID: String,
    countUnread: Bool,
    configurationGeneration: Int
  ) {
    pendingMessagesByProfile[spaceID, default: []].append(
      PendingIncomingMessage(
        message: message,
        countUnread: countUnread,
        configurationGeneration: configurationGeneration
      )
    )
    guard messageFlushTask == nil else { return }
    messageFlushTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(40))
      guard !Task.isCancelled else { return }
      await self?.flushPendingMessages()
    }
  }

  private func flushPendingMessages() async {
    messageFlushTask = nil
    let pending = pendingMessagesByProfile
    pendingMessagesByProfile = [:]
    guard !pending.isEmpty else { return }
    let flushGeneration = configurationGeneration
    let current = pending.mapValues { values in
      values.filter { $0.configurationGeneration == flushGeneration }
    }.filter { !$0.value.isEmpty }
    let targetHistories = histories
    for (spaceID, values) in current {
      applyBatch(values, spaceID: spaceID)
    }
    for (spaceID, values) in current {
      if let history = targetHistories[spaceID] {
        _ = await history.recordBatch(values.map(\.message))
      }
    }
  }

  private func applyBatch(
    _ incomingMessages: [PendingIncomingMessage],
    spaceID: String
  ) {
    guard !incomingMessages.isEmpty else { return }
    var messages = messagesByProfile[spaceID] ?? []
    var unreadDelta = 0
    let inserted = HermesChatMessageMerge.applyBatch(incomingMessages.map(\.message), to: &messages)
    for (pending, wasInserted) in zip(incomingMessages, inserted) {
      if wasInserted && pending.countUnread { unreadDelta += 1 }
    }
    guard messages != messagesByProfile[spaceID] else { return }
    messages.sort(by: Self.messageOrder)
    if messages.count > 20_000 { messages.removeFirst(messages.count - 20_000) }
    messagesByProfile[spaceID] = messages
    if unreadDelta > 0 { unreadByProfile[spaceID, default: 0] += unreadDelta }
  }

  @discardableResult
  func markAwaiting(_ spaceID: String) -> UInt64 {
    awaitingTasks.removeValue(forKey: spaceID)?.cancel()
    nextAwaitingGeneration &+= 1
    let generation = nextAwaitingGeneration
    awaitingGenerations[spaceID] = generation
    awaitingProfiles.insert(spaceID)
    awaitingTasks[spaceID] = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(120))
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      self?.expireAwaiting(spaceID, generation: generation)
    }
    return generation
  }

  func expireAwaiting(_ spaceID: String, generation: UInt64) {
    guard awaitingGenerations[spaceID] == generation else { return }
    awaitingGenerations.removeValue(forKey: spaceID)
    awaitingTasks.removeValue(forKey: spaceID)
    awaitingProfiles.remove(spaceID)
    removeAwaitingActions(spaceID: spaceID)
  }

  private func cancelAwaiting(_ spaceID: String) {
    awaitingGenerations.removeValue(forKey: spaceID)
    awaitingTasks.removeValue(forKey: spaceID)?.cancel()
    awaitingProfiles.remove(spaceID)
    removeAwaitingActions(spaceID: spaceID)
  }

  @discardableResult
  func cancelAwaiting(_ spaceID: String, generation: UInt64) -> Bool {
    guard awaitingGenerations[spaceID] == generation else { return false }
    awaitingGenerations.removeValue(forKey: spaceID)
    awaitingTasks.removeValue(forKey: spaceID)?.cancel()
    awaitingProfiles.remove(spaceID)
    removeAwaitingActions(spaceID: spaceID)
    return true
  }

  func registerAwaitingAction(_ actionID: String, spaceID: String, generation: UInt64) {
    actionAwaitingGenerations[actionID] = PendingActionAwaiting(
      spaceID: spaceID,
      generation: generation
    )
  }

  private func removeAwaitingActions(spaceID: String) {
    actionAwaitingGenerations = actionAwaitingGenerations.filter { $0.value.spaceID != spaceID }
  }

  private func markTyping(_ spaceID: String) {
    typingTasks.removeValue(forKey: spaceID)?.cancel()
    nextTypingGeneration &+= 1
    let generation = nextTypingGeneration
    let timeout = typingTimeout
    typingGenerations[spaceID] = generation
    typingProfiles.insert(spaceID)
    typingTasks[spaceID] = Task { [weak self] in
      do {
        try await Task.sleep(for: timeout)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      self?.expireTyping(spaceID, generation: generation)
    }
  }

  private func expireTyping(_ spaceID: String, generation: UInt64) {
    guard typingGenerations[spaceID] == generation else { return }
    typingGenerations.removeValue(forKey: spaceID)
    typingTasks.removeValue(forKey: spaceID)
    typingProfiles.remove(spaceID)
  }

  private func cancelTyping(_ spaceID: String) {
    typingGenerations.removeValue(forKey: spaceID)
    typingTasks.removeValue(forKey: spaceID)?.cancel()
    typingProfiles.remove(spaceID)
  }

  private func clearTyping() {
    for task in typingTasks.values { task.cancel() }
    typingTasks = [:]
    typingGenerations = [:]
    typingProfiles = []
  }

  #if os(iOS)
  static func mobileRetryDelay(_ attempt: Int) -> Double {
    attempt == 0 ? 0.5 : min(45, pow(2, Double(min(6, attempt))))
  }
  #endif

  private func handleDisconnect(reason: String) {
    guard started, !isTransportSuspended else { return }
    clearTyping()
    connectionState = .disconnected(reason)
    recentRefreshProfileID = nil
    isRefreshingMessages = false
    cancelScheduledReconnect()
    #if os(iOS)
    pendingMobileSync = [:]
    guard mobileOnline else { return }
    let base = Self.mobileRetryDelay(reconnectAttempt)
    #else
    let exponent = min(reconnectAttempt, 4)
    let base = min(45.0, 2.0 * pow(2.0, Double(exponent)))
    #endif
    let jitter = Double.random(in: 0...(base / 4))
    reconnectAttempt += 1
    #if os(iOS)
    let epoch = mobileEpoch
    let delay = Int(((base + jitter) * 1000).rounded())
    onConnectionEvent?("\(reason) · \(delay) 毫秒后重试")
    #endif
    reconnectTask = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(base + jitter))
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      #if os(iOS)
      guard self?.mobileEpoch == epoch else { return }
      #endif
      await self?.runScheduledReconnect()
    }
  }

  private func cancelScheduledReconnect() {
    reconnectTask?.cancel()
    reconnectTask = nil
  }

  private func runScheduledReconnect() async {
    reconnectTask = nil
    await connectConfiguredProfiles()
  }

  private func cacheProfiles(_ profiles: [HermesChatProfile]) {
    guard let data = try? JSONEncoder().encode(profiles) else { return }
    defaults.set(data, forKey: "hermes_chat_profiles_v1")
  }

  private static func messageOrder(
    _ left: HermesChatMessage,
    _ right: HermesChatMessage
  ) -> Bool {
    if left.sentAt != right.sentAt { return left.sentAt < right.sentAt }
    if left.sequence != right.sequence { return left.sequence < right.sequence }
    return left.id < right.id
  }

  nonisolated static func normalizedRefreshLookbackDays(_ days: Int) -> Int {
    min(3_650, max(1, days))
  }

  private struct PendingIncomingMessage {
    let message: HermesChatMessage
    let countUnread: Bool
    let configurationGeneration: Int
  }

  private struct PendingActionAwaiting {
    let spaceID: String
    let generation: UInt64
  }

  private func cachedProfiles() -> [HermesChatProfile] {
    guard let data = defaults.data(forKey: "hermes_chat_profiles_v1"),
      let decoded = try? JSONDecoder().decode([HermesChatProfile].self, from: data)
    else { return [] }
    return (try? Self.validate(profiles: decoded)) ?? []
  }

  private static func validate(profiles: [HermesChatProfile]) throws -> [HermesChatProfile] {
    guard !profiles.isEmpty, profiles.count <= 32 else { throw HermesChatStoreError.invalidProfiles }
    var seen = Set<String>()
    return try profiles.map { profile in
      let id = profile.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let label = profile.label.trimmingCharacters(in: .whitespacesAndNewlines)
      guard id.range(of: "^[a-z0-9][a-z0-9_-]{0,63}$", options: .regularExpression)
        == id.startIndex..<id.endIndex,
        !label.isEmpty, label.count <= 40, seen.insert(id).inserted
      else { throw HermesChatStoreError.invalidProfiles }
      return HermesChatProfile(id: id, label: label)
    }
  }

  private static func message(_ error: Error) -> String {
    if let value = (error as? LocalizedError)?.errorDescription, !value.isEmpty { return value }
    let value = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? "Hermes 操作失败，请稍后重试。" : value
  }

  private static func writeTemporaryAttachment(
    _ data: Data,
    descriptor: HermesChatAttachmentDescriptor,
    spaceID: String
  ) throws -> URL {
    let base = FileManager.default.temporaryDirectory
      .appendingPathComponent("MyNotes-Hermes", isDirectory: true)
      .appendingPathComponent(spaceID, isDirectory: true)
    try FileManager.default.createDirectory(
      at: base,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    let filename = URL(fileURLWithPath: descriptor.name).lastPathComponent
    let url = base.appendingPathComponent("\(descriptor.id)-\(filename)", isDirectory: false)
    try data.write(to: url, options: [.atomic])
    try? FileManager.default.setAttributes(
      [.posixPermissions: 0o600],
      ofItemAtPath: url.path
    )
    return url
  }
}

#if DEBUG
  private final class PreviewHermesKeyStore: HermesChatKeyStoring, @unchecked Sendable {
    func loadKey(spaceID: String) -> String? { nil }
    func saveKey(_ key: String, spaceID: String) throws {}
    func removeKey(spaceID: String) throws {}
  }
#endif

public enum HermesChatStoreError: LocalizedError, Sendable {
  case invalidProfiles
  case unsupportedAttachment(String)
  case invalidAttachmentSize
  case configurationChanged
  case connectionChanged

  public var errorDescription: String? {
    switch self {
    case .invalidProfiles: "Hermes profile 配置无效。"
    case .unsupportedAttachment(let name): "暂不支持附件“\(name)”的文件类型。"
    case .invalidAttachmentSize: "附件必须是 10 MiB 以内的普通文件。"
    case .configurationChanged: "聊天配置已更新，请检查会话后重试。"
    case .connectionChanged: "聊天连接已切换，请在连接恢复后重试。"
    }
  }
}
