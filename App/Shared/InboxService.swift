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
      do { try queue.enqueue(note) } catch { return .failed(.storage) }
      // Closing Share can end the process, so ask for a later pass before sending.
      if fromExtension { scheduleRefresh() }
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
      do { try queue.enqueue(note) } catch { break }
      ids.append(note.id)
    }
    if fromExtension {
      if !ids.isEmpty { scheduleRefresh() }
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
    if let active = uploads[id] {
      // Retry should not wait out a pause between automatic attempts.
      if trigger == .manual { pauses[id]?.cancel() }
      return await active.value
    }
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
  @discardableResult
  private func startUpload(
    _ id: UUID, queue: CaptureQueue, trigger: CaptureQueue.Trigger, userInitiated: Bool
  ) -> Task<SaveOutcome, Never> {
    if let active = uploads[id] { return active }
    let task = Task {
      let entry = try? queue.entry(id)
      let file = entry?.attachment
      #if UPLINK_APP
        var client = self.client
        let live = self === InboxService.shared && !fromExtension
        if live, entry != nil, let owner = uploads[id] {
          await UploadActivity.shared.begin(
            id, fileSize: file?.size, userInitiated: userInitiated
          ) { owner.cancel() }
          client = client.reportingProgress { percent in
            Task { @MainActor in UploadActivity.shared.update(id, percent: percent) }
          }
        }
      #endif
      var manual = trigger == .manual
      var outcome = await transfer(
        id, file: file != nil, queue: queue, trigger: trigger, client: client)
      // The foreground scan stops with the scene, so retry here while iOS lets the app run.
      for _ in 0..<3 where !manual {
        guard let delay = retryDelay(id, queue: queue) else { break }
        manual = await !pause(id, for: delay)
        guard !Task.isCancelled else { break }
        outcome = await transfer(
          id, file: true, queue: queue, trigger: manual ? .manual : .scheduled, client: client)
      }
      if manual, retryDelay(id, queue: queue) != nil {
        // Show this result now. The same activity continues with the automatic retries.
        uploads[id] = nil
        startUpload(id, queue: queue, trigger: .scheduled, userInitiated: userInitiated)
        return outcome
      }
      #if UPLINK_APP
        if live { await UploadActivity.shared.finish(id, outcome: outcome) }
      #endif
      uploads[id] = nil
      return outcome
    }
    uploads[id] = task
    return task
  }

  private var pauses: [UUID: Task<Void, any Error>] = [:]

  /// Wait out the queue's first short delays (2, 4 and 8 seconds), but never a rate limit.
  /// Text uploads quickly, and a scan sends it one at a time, so it waits for the next scan.
  private func retryDelay(_ id: UUID, queue: CaptureQueue) -> TimeInterval? {
    guard !Task.isCancelled, !fromExtension, let entry = try? queue.entry(id),
      entry.attachment != nil, entry.state == .queued || entry.state == .unconfirmed,
      let delay = entry.nextAttempt?.timeIntervalSinceNow, delay <= 8
    else { return nil }
    return max(0, delay)
  }

  /// False when a manual retry ended the pause early, or the upload was cancelled.
  private func pause(_ id: UUID, for delay: TimeInterval) async -> Bool {
    // Land just after the deadline so the queue accepts the claim.
    let timer = Task { try await Task.sleep(for: .seconds(delay + 0.05)) }
    pauses[id] = timer
    defer { pauses[id] = nil }
    return await withTaskCancellationHandler {
      (try? await timer.value) != nil
    } onCancel: {
      timer.cancel()
    }
  }

  // Parallel writes to one branch conflict on GitHub, so files take turns. Text skips the
  // line rather than wait for a large file. Wait before claiming a record so a backlog
  // never consumes its lease.
  private var sendingFile = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  private func transfer(
    _ id: UUID, file: Bool, queue: CaptureQueue, trigger: CaptureQueue.Trigger,
    client: GitHubClient
  ) async -> SaveOutcome {
    if file {
      if sendingFile {
        await withCheckedContinuation { waiting.append($0) }
      } else {
        sendingFile = true
      }
    }
    defer {
      if file {
        if waiting.isEmpty { sendingFile = false } else { waiting.removeFirst().resume() }
      }
    }
    guard !Task.isCancelled else { return .queued }
    return await queue.deliver(id, client: client, trigger: trigger) { [keychain] in
      try await keychain.read()
    }
  }

  /// Work iOS can finish in a short background refresh, oldest first. Larger files would
  /// use mobile data on every pass without finishing.
  private nonisolated func refreshable(_ entries: [QueueEntry]) -> [QueueEntry] {
    entries.reversed().filter {
      $0.isDue(at: .distantFuture) && ($0.attachment?.size ?? 0) <= AttachmentInfo.limit
    }
  }

  /// Call synchronously when leaving the app. iOS may suspend it soon after.
  nonisolated func requestRefresh() {
    guard demo == nil, let snapshot = try? queue?.snapshot(),
      !refreshable(snapshot.entries).isEmpty
    else { return }
    scheduleRefresh()
  }

  /// A refresh owns only its own attempts. Never join or cancel a foreground upload.
  func refreshUnfinished() async -> Bool {
    guard !fromExtension, demo == nil, !Task.isCancelled, let snapshot = try? snapshot()
    else { return false }
    let unfinished = refreshable(snapshot.entries)
    // Ask for the next pass first. iOS can end the app before this one returns.
    if !unfinished.isEmpty { scheduleRefresh() }
    let now = Date()
    let due = unfinished.filter { $0.isDue(at: now) }
      .sorted {
        // A slow capture can exhaust every refresh, so a new try sends it to the back. Don't
        // compare attempt counts. They include quick offline failures in the foreground.
        let first = $0.nextAttempt ?? .distantPast
        let second = $1.nextAttempt ?? .distantPast
        if first != second { return first < second }
        return ($0.attachment?.size ?? 0) < ($1.attachment?.size ?? 0)
      }
    let complete = await sendInTurn(due.map(\.id))
    return complete && !snapshot.hasUnreadable
  }

  /// Runs in the caller's task, so it stops with Share or the refresh deadline. A concurrent
  /// app scan must win the same on-disk claim before either process can send a request.
  @discardableResult
  func sendInTurn(
    _ ids: [UUID], report: @MainActor @Sendable (QueueEntry) -> Void = { _ in }
  ) async -> Bool {
    guard demo == nil, let queue else { return false }
    var complete = true
    for id in ids {
      guard !Task.isCancelled else { return false }
      // Skip a file while the app sends another. Waiting could outlast the deadline.
      guard uploads[id] == nil, let entry = try? queue.entry(id),
        entry.attachment == nil || !sendingFile
      else {
        complete = false
        continue
      }
      _ = await transfer(
        id, file: entry.attachment != nil, queue: queue, trigger: .scheduled, client: client)
      let latest = try? queue.entry(id)
      if let latest { await report(latest) }
      if latest?.state != .saved { complete = false }
    }
    return complete && !Task.isCancelled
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
    guard !Task.isCancelled else { return }
    let trigger: CaptureQueue.Trigger = onActivation ? .activation : .scheduled
    let due = items.reversed().filter { item in
      uploads[item.id] == nil && (item.isDue(at: Date()) || (onActivation && item.state == .paused))
    }
    // Register files first so they continue if the scene goes away while text is sending.
    // They take turns, and text does not wait for them.
    let files = demo == nil ? due.filter { $0.attachment != nil } : []
    var tasks: [Task<SaveOutcome, Never>] = []
    if let queue {
      tasks = files.map {
        startUpload(
          $0.id, queue: queue, trigger: trigger,
          userInitiated: onActivation && $0.state == .queued && $0.isUnsent && $0.reason == nil)
      }
    }
    for item in due where demo != nil || item.attachment == nil {
      if demo == nil { await report(.starting(item.id)) }
      guard !Task.isCancelled else { return }
      _ = await deliver(item.id, trigger: trigger)
      await reportResult(item.id, report: report)
    }
    for (file, task) in zip(files, tasks) {
      _ = await task.value
      await reportResult(file.id, report: report)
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
  func discard(_ selected: QueueEntry) async throws -> CaptureQueue.DiscardResult {
    guard let queue else { throw CaptureFailure.storage }
    // A transfer waiting for a slot has no claim yet. The queue checks the current
    // owner under its lock, so it can still reject a discard that raced a real upload.
    let result = try queue.discard(selected)
    guard result != .blocked else { return result }
    uploads[selected.id]?.cancel()
    #if UPLINK_APP
      if self === InboxService.shared && !fromExtension {
        await UploadActivity.shared.discard(selected.id)
      }
    #endif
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
