import Foundation
import KnowledgeHubCore
import Synchronization

/// Shared with the picker so Back can invalidate even a completed lookup synchronously.
final class DiscoveryAttempt: Sendable {
  private let state = Mutex((cancelled: false, token: String?.none))

  func cancel() {
    state.withLock { $0 = (true, nil) }
  }

  fileprivate func check() throws {
    try Task.checkCancellation()
    if state.withLock({ $0.cancelled }) { throw CancellationError() }
  }

  fileprivate func remember(_ token: String) throws {
    try state.withLock {
      guard !$0.cancelled else { throw CancellationError() }
      $0.token = token
    }
  }

  /// Consume the selection once, including when confirmation fails.
  fileprivate func takeToken() throws -> String {
    try state.withLock {
      guard let token = $0.token else { throw CancellationError() }
      $0.token = nil
      return token
    }
  }
}

struct RepositoryChoices: Sendable {
  fileprivate let attempt: DiscoveryAttempt
  let repositories: [Repository]

  var initialSelection: Repository? {
    repositories.count == 1 ? repositories.first : nil
  }
}

/// One setup session per settings flow. Only Connect persists the pending token.
actor InboxService {
  static let shared = InboxService(scheduleRefresh: ShareRefresh.schedule)
  private static var container: URL? {
    FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: "group.dev.valtteriluoma.knowledgehub"
    )
  }

  static var sharedQueue: CaptureQueue? {
    container.map {
      CaptureQueue(directory: $0.appending(path: "Captures", directoryHint: .isDirectory))
    }
  }

  static var demoRoot: URL? { container?.appending(path: "Demo", directoryHint: .isDirectory) }

  static func current(in root: URL? = demoRoot) throws -> InboxService {
    guard let root else { throw CaptureFailure.storage }
    guard let demo = try DemoInbox.current(in: root) else { return .shared }
    return InboxService(demo: demo)
  }

  func startDemo(in root: URL? = InboxService.demoRoot) async throws -> InboxService {
    guard let root, demo == nil, !fromExtension, try await keychain.read() == nil else {
      throw CaptureFailure.destinationChanged
    }
    discovery?.cancel()
    return InboxService(demo: try DemoInbox.start(in: root))
  }

  nonisolated let demo: DemoInbox?
  nonisolated let queue: CaptureQueue?
  nonisolated let fromExtension: Bool
  private var uploads: [UUID: Task<SaveOutcome, Never>] = [:]
  private var resuming = false
  private var pendingActivation = false
  private let keychain: any AccountStore
  private let client: GitHubClient
  private let scheduleRefresh: @Sendable () -> Void
  private weak var discovery: DiscoveryAttempt?

  init(
    keychain: any AccountStore = AccountKeychain.shared, client: GitHubClient = GitHubClient(),
    queue: CaptureQueue? = InboxService.sharedQueue,
    fromExtension: Bool = Bundle.main.bundleURL.pathExtension == "appex",
    demo: DemoInbox? = nil, scheduleRefresh: @escaping @Sendable () -> Void = {}
  ) {
    self.scheduleRefresh = scheduleRefresh
    self.demo = demo
    self.queue = demo?.queue ?? queue
    self.fromExtension = fromExtension
    self.keychain = keychain
    self.client = client
  }

  func destination() async throws -> Repository? {
    if let demo {
      _ = try demo.isOffline()
      return DemoInbox.repository
    }
    return try await keychain.read()?.repository
  }

  /// Supply a new token to connect or replace credentials. Omit it to switch repos.
  func discover(token: String? = nil, attempt: DiscoveryAttempt = DiscoveryAttempt()) async throws
    -> RepositoryChoices
  {
    guard demo == nil else { throw CaptureFailure.destinationChanged }
    try attempt.check()
    discovery?.cancel()
    discovery = attempt
    do {
      let credential: String
      if let token {
        credential = token.trimmingCharacters(in: .whitespacesAndNewlines)
      } else {
        guard let saved = try await keychain.read() else { throw CaptureFailure.unconfigured }
        credential = saved.token
      }
      let repositories = try await client.repositories(token: credential) { try attempt.check() }
      try attempt.check()
      if !repositories.isEmpty { try attempt.remember(credential) }
      return RepositoryChoices(attempt: attempt, repositories: repositories)
    } catch {
      defer { attempt.cancel() }
      try attempt.check()
      throw error
    }
  }

  func connect(_ repository: Repository, from choices: RepositoryChoices) async throws -> Repository
  {
    guard demo == nil else { throw CaptureFailure.destinationChanged }
    let attempt = choices.attempt
    guard discovery === attempt, choices.repositories.contains(repository)
    else { throw CancellationError() }
    let token = try attempt.takeToken()
    defer { attempt.cancel() }
    try attempt.check()
    let account: GitHubAccount
    do {
      account = try await client.connect(repository: repository, token: token)
    } catch {
      try attempt.check()
      throw error
    }
    try attempt.check()
    try await keychain.store(account) { try attempt.check() }
    // A successful Keychain write is committed even if the caller cancelled during it.
    for upload in uploads.values { upload.cancel() }
    return account.repository
  }

  func disconnect() async throws {
    guard demo == nil else { throw CaptureFailure.destinationChanged }
    discovery?.cancel()
    try await keychain.remove()
    for upload in uploads.values { upload.cancel() }
  }

  func submit(_ note: InboxNote, recheck: Bool) async -> SaveOutcome {
    guard let queue else { return .failed(.storage) }
    if !recheck {
      let sharedFile = fromExtension && demo == nil && note.attachment != nil
      do { try queue.enqueue(note, sharedFile: sharedFile) } catch { return .failed(.storage) }
      if sharedFile { scheduleRefresh() }
    }
    // First show the durable receipt. The editor starts the transfer from there.
    if fromExtension, note.attachment?.info.requiresApp == true, !recheck || demo != nil {
      return .queued
    }
    return await deliver(note.id)
  }

  /// Keep the committed prefix even if a later file fails. A retry must only see the remainder.
  func enqueueFiles(_ draft: Capture, to repository: Repository) -> (
    ids: [UUID], error: CaptureFailure?
  ) {
    guard let queue else { return ([], .storage) }
    let notes: [InboxNote]
    do { notes = try draft.notes(for: repository) } catch {
      return ([], error as? CaptureFailure ?? .invalidCapture)
    }
    var ids: [UUID] = []
    for note in notes {
      do { try queue.enqueue(note, sharedFile: fromExtension && demo == nil) } catch { break }
      ids.append(note.id)
    }
    if fromExtension {
      if demo == nil && !ids.isEmpty { scheduleRefresh() }
    } else {
      for id in ids {
        if let demo {
          _ = try? demo.save(id)
        } else {
          _ = startUpload(id, queue: queue, trigger: .scheduled, userInitiated: true)
        }
      }
    }
    return (ids, ids.count == notes.count ? nil : .storage)
  }

  func deliver(_ id: UUID, trigger: CaptureQueue.Trigger = .manual) async -> SaveOutcome {
    guard let queue else { return .failed(.storage) }
    if let demo {
      // The note was already enqueued. Preserve that distinction on a local write error.
      do { return try demo.save(id) } catch { return .unconfirmed }
    }
    if let active = uploads[id] { return await active.value }
    let task = startUpload(id, queue: queue, trigger: trigger, userInitiated: trigger == .manual)
    guard trigger == .manual else { return await task.value }
    return await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  // Register before yielding. Scheduled work survives the scene task going away, and a
  // foreground scan or History retry joins the original transfer instead of reclaiming it.
  private func startUpload(
    _ id: UUID, queue: CaptureQueue, trigger: CaptureQueue.Trigger, userInitiated: Bool
  ) -> Task<SaveOutcome, Never> {
    if let active = uploads[id] { return active }
    let task = Task {
      defer { uploads[id] = nil }
      #if UPLINK_APP
        var client = self.client
        let live = self === InboxService.shared && !fromExtension
        if live, let owner = uploads[id] {
          await UploadActivity.shared.begin(id, userInitiated: userInitiated) { owner.cancel() }
          client = client.reportingProgress { percent in
            Task { @MainActor in UploadActivity.shared.update(id, percent: percent) }
          }
        }
      #endif
      let outcome = await transfer(id, queue: queue, trigger: trigger, client: client)
      #if UPLINK_APP
        if live { await UploadActivity.shared.finish(id, outcome: outcome) }
      #endif
      return outcome
    }
    uploads[id] = task
    return task
  }

  // Two transfers bound both local Base64 scratch space and competing GitHub commits.
  // Wait before claiming a record so a backlog never consumes its lease.
  private var transferring = 0
  private var waiting: [CheckedContinuation<Void, Never>] = []

  private func transfer(
    _ id: UUID, queue: CaptureQueue, trigger: CaptureQueue.Trigger, client: GitHubClient
  ) async -> SaveOutcome {
    if transferring < 2 {
      transferring += 1
    } else {
      await withCheckedContinuation { waiting.append($0) }
    }
    defer {
      if waiting.isEmpty { transferring -= 1 } else { waiting.removeFirst().resume() }
    }
    guard !Task.isCancelled else { return .queued }
    return await queue.deliver(id, client: client, trigger: trigger) { [keychain] in
      try await keychain.read()
    }
  }

  /// A refresh owns only its own attempts. Never join or cancel a foreground upload.
  func refreshSharedFiles() async -> Bool {
    guard !fromExtension, demo == nil, !Task.isCancelled, let snapshot = try? snapshot()
    else { return false }
    let now = Date()
    let pending = snapshot.entries.reversed().filter {
      $0.sharedFile == true && $0.isDue(at: .distantFuture)
    }
    let due = pending.filter { $0.isDue(at: now) && uploads[$0.id] == nil }
    // A single request can cover multiple selections. If an owner renewed its
    // lease or iOS interrupts the pass, give the remaining work another chance.
    let complete = await sendSharedFiles(due.map(\.id))
    if due.count < pending.count || Task.isCancelled || (!complete && transferring > 0) {
      scheduleRefresh()
    }
    return complete && !snapshot.hasUnreadable
  }

  /// Structured children stop with Share or the refresh deadline. A concurrent app
  /// scan must win the same on-disk claim before either process can send a request.
  @discardableResult
  func sendSharedFiles(
    _ ids: [UUID], report: @MainActor @Sendable (QueueEntry) -> Void = { _ in }
  ) async -> Bool {
    guard demo == nil, let queue else { return false }
    if ids.isEmpty { return true }
    guard transferring < 2 else { return false }
    return await withTaskGroup(of: QueueEntry?.self) { group in
      var pending = ids.makeIterator()
      for _ in 0..<(2 - transferring) {
        guard let id = pending.next() else { break }
        group.addTask { await self.sendSharedFile(id, queue: queue) }
      }
      var complete = true
      for await item in group {
        if let item { await report(item) }
        if item?.state != .saved { complete = false }
        if !Task.isCancelled, let id = pending.next() {
          group.addTask { await self.sendSharedFile(id, queue: queue) }
        }
      }
      return complete && !Task.isCancelled
    }
  }

  private func sendSharedFile(_ id: UUID, queue: CaptureQueue) async -> QueueEntry? {
    guard !Task.isCancelled, transferring < 2, uploads[id] == nil,
      let entry = try? queue.entry(id), entry.sharedFile == true
    else { return nil }
    _ = await transfer(id, queue: queue, trigger: .scheduled, client: client)
    return try? queue.entry(id)
  }

  func entry(_ id: UUID) throws -> QueueEntry {
    guard let queue else { throw CaptureFailure.storage }
    return try queue.entry(id)
  }

  func entries() throws -> [QueueEntry] {
    guard let queue else { throw CaptureFailure.storage }
    return try queue.entries()
  }

  #if DEBUG
    private(set) var snapshotCount = 0
  #endif

  func snapshot() throws -> (entries: [QueueEntry], hasUnreadable: Bool) {
    #if DEBUG
      snapshotCount += 1
    #endif
    guard let queue else { throw CaptureFailure.storage }
    return try queue.snapshot()
  }

  enum UploadUpdate: Sendable {
    case scanned([QueueEntry], hasUnreadable: Bool)
    case starting(UUID)
    case cleared(UUID)
    case finished(QueueEntry)
    case unreadable
  }

  /// A foreground activation may restore access. After that, honor bounded retry dates.
  func resume(
    onActivation: Bool, keeping drafts: [StagedAttachment] = [],
    report: @MainActor @Sendable (UploadUpdate) -> Void = { _ in }
  ) async {
    guard !Task.isCancelled else { return }
    if onActivation {
      pendingActivation = true
      #if UPLINK_APP
        try? queue?.cleanAbandonedFiles(keeping: drafts) { url in
          try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
      #endif
    }
    guard let (items, unreadable) = try? snapshot() else {
      await report(.unreadable)
      return
    }
    // Reserve this scan before yielding to the UI. Later ticks
    // refresh counts without joining the transfer or scheduling more work.
    let scan = UploadUpdate.scanned(items, hasUnreadable: unreadable)
    guard !resuming else {
      await report(scan)
      return
    }
    resuming = true
    defer { resuming = false }
    let onActivation = pendingActivation
    pendingActivation = false
    await report(scan)
    let trigger: CaptureQueue.Trigger = onActivation ? .activation : .scheduled
    var due = items.reversed().filter { item in
      uploads[item.id] == nil && (item.isDue(at: Date()) || (onActivation && item.state == .paused))
    }[...]
    while let item = due.popFirst() {
      guard !Task.isCancelled else { return }
      if let queue, demo == nil, item.attachment != nil {
        // A selection queued by Share should continue together after the user opens Uplink.
        var files = [item]
        while files.count < Capture.maximumFiles, let next = due.first, next.attachment != nil {
          files.append(due.removeFirst())
        }
        let tasks = files.map {
          startUpload(
            $0.id, queue: queue, trigger: trigger,
            userInitiated: onActivation && $0.state == .queued && $0.isUnsent && $0.reason == nil)
        }
        for (file, task) in zip(files, tasks) {
          _ = await task.value
          await reportResult(file.id, report: report)
        }
      } else {
        if demo == nil { await report(.starting(item.id)) }
        guard !Task.isCancelled else { return }
        _ = await deliver(item.id, trigger: trigger)
        await reportResult(item.id, report: report)
      }
    }
  }

  private func reportResult(
    _ id: UUID, report: @MainActor @Sendable (UploadUpdate) -> Void
  ) async {
    do {
      if let latest = try queue?.entry(id) { await report(.finished(latest)) }
    } catch CocoaError.fileReadNoSuchFile {
      await report(.cleared(id))
    } catch {
      await report(.unreadable)
    }
  }
}

extension InboxService {
  func discard(_ selected: QueueEntry) throws -> CaptureQueue.DiscardResult {
    guard let queue else { throw CaptureFailure.storage }
    // A transfer waiting for a slot has no claim yet. The queue checks the current
    // owner under its lock, so it can still reject a discard that raced a real upload.
    let result = try queue.discard(selected)
    if result != .blocked { uploads[selected.id]?.cancel() }
    return result
  }

  func clearCompleted(_ ids: [UUID]) throws {
    guard let queue else { throw CaptureFailure.storage }
    try queue.clearCompleted(ids: ids)
  }

  func checkConnection(_ repo: Repository) async throws -> Repository {
    guard demo == nil else { throw CaptureFailure.destinationChanged }
    guard let account = try await keychain.read(), account.repository == repo else {
      throw CaptureFailure.destinationChanged
    }
    let verified = try await client.connect(repository: repo, token: account.token)
    try Task.checkCancellation()
    guard let latest = try await keychain.read(), latest.repository == repo,
      latest.token == account.token
    else {
      throw CaptureFailure.destinationChanged
    }
    return verified.repository
  }
}
