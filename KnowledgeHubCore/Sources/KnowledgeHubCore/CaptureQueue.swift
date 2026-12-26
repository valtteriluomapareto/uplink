import Darwin
import Foundation

public struct QueueEntry: Codable, Identifiable, Sendable {
  public enum State: String, Codable, Sendable {
    case queued, uploading, unconfirmed, paused, failed, conflicted, saved
  }
  public let id: UUID
  public let created: Date
  public internal(set) var repository: Repository
  public var path: String { "inbox/\(id.uuidString.lowercased()).md" }
  public internal(set) var state: State = .queued
  public internal(set) var reason: CaptureFailure?
  public internal(set) var nextAttempt: Date?
  var bytes: Data?
  // Optional fields keep pre-attachment records readable.
  public internal(set) var attachment: AttachmentInfo?
  public internal(set) var attachmentVerified: Bool?
  public var attachmentPath: String? { attachment.map { "inbox/" + $0.relativePath(id) } }
  // Legacy records have no evidence about writes made on earlier attempts.
  var remotePossible: Bool?
  // Only live attachments explicitly submitted in Share opt in to an iOS refresh.
  public internal(set) var sharedFile: Bool?
  /// Kept with the saved receipt until the user clears History.
  public internal(set) var summary: CaptureSummary?
  var owner: UUID?

  /// Proof that no request could have stored this capture on GitHub.
  public var isUnsent: Bool {
    guard [.queued, .paused, .failed].contains(state), owner == nil,
      !uncertain, attachmentVerified != true
    else { return false }
    return remotePossible == false || (remotePossible == nil && attempts == 0)
  }

  /// An interrupted upload is reclaimed automatically. An interrupted conflict check is not.
  public func canDiscard(at date: Date) -> Bool {
    switch state {
    case .saved, .uploading: false
    case .conflicted: !isCheckingConflict(at: date)
    case .queued, .unconfirmed, .paused, .failed: true
    }
  }

  var attempts = 0
  public internal(set) var uncertain = false

  public func isCheckingConflict(at date: Date) -> Bool {
    state == .conflicted && owner != nil && (nextAttempt ?? .distantPast) > date
  }

  public func isDue(at date: Date) -> Bool {
    switch state {
    case .queued, .uploading, .unconfirmed:
      return nextAttempt.map { $0 <= date } ?? true
    case .failed, .conflicted, .saved, .paused: return false
    }
  }

  mutating func record(_ outcome: SaveOutcome, now: Date) {
    let checkingConflict = state == .conflicted
    owner = nil
    nextAttempt = nil
    reason = nil
    switch outcome {
    case .saved:
      state = .saved
      bytes = nil
      attachment = nil
      sharedFile = nil
      attachmentVerified = nil
      uncertain = false
      attempts = 0
    case .conflict: state = .conflicted
    case .queued: state = .queued
    case .unconfirmed:
      state = .unconfirmed
      uncertain = true
    case .failed(let failure):
      reason = failure
      switch failure {
      case .offline, .rateLimited, .unavailable, .repositoryNotFound:
        state = uncertain ? .unconfirmed : .queued
      case .keychain, .authentication, .accessDenied, .unconfigured, .unsafeDestination,
        .destinationChanged:
        state = .paused
      default: state = .failed
      }
    }
    // Only successful repair lifts a conflict. An interrupted or inconclusive
    // check must never opt the capture back into automatic delivery.
    if checkingConflict && state != .saved {
      state = .conflicted
      if outcome == .unconfirmed { reason = .unavailable }
    }
    if state == .queued || state == .unconfirmed {
      let delay = reason == .rateLimited ? 60 : min(60, 2 << min(5, max(0, attempts - 1)))
      nextAttempt = now.addingTimeInterval(TimeInterval(delay))
    }
  }
}

/// One atomically replaced file per capture. The lock protects only local transitions.
/// No network operation or Swift suspension point holds a file lock.
public struct CaptureQueue: Sendable {
  let directory: URL
  let demoRoot: URL?

  public init(directory: URL) {
    self.directory = directory
    demoRoot = nil
  }

  init(demoDirectory: URL, root: URL) {
    directory = demoDirectory
    demoRoot = root
  }

  private func file(_ id: UUID) -> URL {
    directory.appending(path: id.uuidString + ".plist")
  }

  func locked<T>(_ work: () throws -> T) throws -> T {
    if let demoRoot {
      // The lock outlives every session. A late provider must never recreate its directory.
      return try CaptureQueue(directory: demoRoot).locked {
        guard FileManager.default.fileExists(atPath: directory.path) else {
          throw CaptureFailure.storage
        }
        return try work()
      }
    }
    let fm = FileManager.default
    if !fm.fileExists(atPath: directory.path) {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    #if os(iOS)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var url = directory
      try url.setResourceValues(values)
    #endif
    let fd = open(directory.appending(path: ".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CaptureFailure.storage }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw CaptureFailure.storage }
    return try work()
  }

  func read(_ id: UUID) throws -> QueueEntry {
    var entry = try PropertyListDecoder().decode(QueueEntry.self, from: Data(contentsOf: file(id)))
    guard entry.id == id else { throw CaptureFailure.storage }
    // Every save reads the record first, so this is stored before the note is deleted.
    if entry.summary == nil, let bytes = entry.bytes {
      entry.summary = CaptureSummary(note: bytes, id: id, attachment: entry.attachment)
    }
    return entry
  }

  func write(_ entry: QueueEntry) throws {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    try persist(encoder.encode(entry), at: file(entry.id))
  }

  func persist(_ data: Data, at url: URL) throws {
    var options: Data.WritingOptions = .atomic
    #if os(iOS)
      options.insert(.completeFileProtection)
    #endif
    try data.write(to: url, options: options)
  }

  public func enqueue(_ note: InboxNote, sharedFile: Bool = false) throws {
    guard (demoRoot != nil) == (note.repository == DemoInbox.repository) else {
      throw CaptureFailure.destinationChanged
    }
    if let attachment = note.attachment {
      guard attachment.url.deletingLastPathComponent().path == directory.path,
        try attachment.info.matchesFile(attachment.url)
      else { throw CaptureFailure.storage }
    }
    try locked {
      try Task.checkCancellation()
      guard !FileManager.default.fileExists(atPath: file(note.id).path) else {
        throw CaptureFailure.storage
      }
      if let attachment = note.attachment {
        // The protected draft and payload share a directory. Keep the draft until commit.
        try FileManager.default.linkItem(at: attachment.url, to: payload(note.id))
      }
      do {
        try write(
          QueueEntry(
            id: note.id, created: note.created, repository: note.repository, bytes: note.bytes,
            attachment: note.attachment?.info,
            attachmentVerified: note.attachment == nil ? nil : false, remotePossible: false,
            sharedFile: sharedFile && demoRoot == nil && note.attachment != nil ? true : nil))
        if let attachment = note.attachment {
          try? FileManager.default.removeItem(at: attachment.url)
        }
      } catch {
        if note.attachment != nil { try? FileManager.default.removeItem(at: payload(note.id)) }
        throw error
      }
    }
  }

  /// Keep note bodies out of scheduling and History snapshots.
  public func entry(_ id: UUID) throws -> QueueEntry {
    var item = try read(id)
    item.bytes = nil
    return item
  }

  public func entries() throws -> [QueueEntry] {
    try snapshot().entries
  }

  public func snapshot() throws -> (entries: [QueueEntry], hasUnreadable: Bool) {
    let urls: [URL]
    do {
      urls = try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
    } catch CocoaError.fileReadNoSuchFile {
      return ([], false)
    }
    var unreadable = false
    let entries = urls.compactMap { url -> QueueEntry? in
      guard url.pathExtension == "plist",
        let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
      else { return nil }
      do {
        return try entry(id)
      } catch CocoaError.fileReadNoSuchFile {
        // Another process may have just cleared a saved receipt.
        return nil
      } catch {
        unreadable = true
        return nil
      }
    }.sorted { $0.created > $1.created }
    return (entries, unreadable)
  }

  public enum Trigger: Sendable { case manual, scheduled, activation }

  /// A crashed owner leaves a recoverable record. The lease exceeds one 30s request.
  func claim(_ id: UUID, now: Date, trigger: Trigger = .manual) throws -> QueueEntry? {
    try locked {
      var entry = try read(id)
      // A stale scheduler snapshot must not override a newer retry deadline.
      if trigger != .manual && !(trigger == .activation && entry.state == .paused) {
        guard entry.isDue(at: now) else { return nil }
      }
      switch entry.state {
      case .saved: return nil
      case .conflicted:
        guard trigger == .manual, !entry.isCheckingConflict(at: now) else { return nil }
        if entry.owner != nil { entry.uncertain = true }
      case .uploading:
        guard entry.isDue(at: now) else { return nil }
        entry.uncertain = true
      default: break
      }
      // Preserve proof of no earlier attempt when upgrading a pristine legacy record.
      if entry.remotePossible == nil && entry.isUnsent { entry.remotePossible = false }
      entry.owner = UUID()
      entry.attempts += 1
      // Retain manual-only eligibility on disk even if the owner dies.
      if entry.state != .conflicted { entry.state = .uploading }
      if entry.attachment != nil { entry.attachmentVerified = false }
      entry.nextAttempt = now.addingTimeInterval(120)
      try write(entry)
      return entry
    }
  }

  func renew(
    _ claim: QueueEntry, now: Date = Date(), verified: Bool? = nil, uncertain: Bool = false,
    writing: Bool = false, repository: Repository? = nil
  ) throws {
    do {
      try locked {
        var current = try read(claim.id)
        guard current.owner == claim.owner, let deadline = current.nextAttempt, deadline > now
        else {
          throw CancellationError()
        }
        // Persist intent before sending a PUT. A process may die before recording its result.
        if writing || verified == true { current.remotePossible = true }
        if let verified { current.attachmentVerified = verified }
        if uncertain { current.uncertain = true }
        if let repository { current.repository = repository }
        current.nextAttempt = now.addingTimeInterval(120)
        try write(current)
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw CaptureFailure.uploadStorage
    }
  }

  func finish(_ claim: QueueEntry, outcome: SaveOutcome) throws -> Bool {
    try locked {
      var current = try read(claim.id)
      guard current.owner == claim.owner else { return false }
      current.record(outcome, now: Date())
      try write(current)
      if current.state == .saved, claim.attachment != nil {
        try? FileManager.default.removeItem(at: payload(claim.id))
      }
      return true
    }
  }

  public func deliver(
    _ id: UUID, client: GitHubClient, trigger: Trigger = .manual,
    credentials: @escaping @Sendable () async throws -> GitHubAccount?
  ) async -> SaveOutcome {
    guard demoRoot == nil else { return .failed(.destinationChanged) }
    do {
      guard let entry = try claim(id, now: Date(), trigger: trigger) else {
        return try result(id)
      }
      let outcome = await deliverClaim(entry, client: client, credentials: credentials)
      guard try finish(entry, outcome: outcome) else { return try result(id) }
      if case .saved = outcome { return outcome }
      return try result(id)
    } catch { return .unconfirmed }
  }

  // Renew only while the transfer is running. A terminated process still releases its claim in two minutes.
  private func deliverClaim(
    _ entry: QueueEntry, client: GitHubClient,
    credentials: @escaping @Sendable () async throws -> GitHubAccount?
  ) async -> SaveOutcome {
    guard entry.attachment != nil else {
      return await upload(entry, client: client, credentials: credentials)
    }
    return await withTaskGroup(of: SaveOutcome.self) { group in
      group.addTask { await upload(entry, client: client, credentials: credentials) }
      group.addTask {
        do {
          while true {
            try await Task.sleep(for: .seconds(40))
            try renew(entry)
          }
        } catch { return .unconfirmed }
      }
      let outcome = await group.next() ?? .unconfirmed
      group.cancelAll()
      return outcome
    }
  }

  private func result(_ id: UUID) throws -> SaveOutcome {
    let entry = try read(id)
    switch entry.state {
    case .saved: return .saved(commit: nil)
    case .conflicted: return .conflict
    case .unconfirmed, .uploading: return .unconfirmed
    case .queued: return .queued
    case .paused, .failed: return .failed(entry.reason ?? .unavailable)
    }
  }

  private func upload(
    _ claim: QueueEntry, client: GitHubClient,
    credentials: @escaping @Sendable () async throws -> GitHubAccount?
  ) async -> SaveOutcome {
    guard let bytes = claim.bytes else { return .failed(.storage) }
    do {
      guard let account = try await credentials() else { return .failed(.unconfigured) }
      // Reconnecting confirms the current name and branch of the same repository.
      let sameRepository = account.repository.id == claim.repository.id
      let destination = sameRepository ? account.repository : claim.repository
      let client = client.authorizingRequests { writing in
        let current: GitHubAccount?
        do {
          current = try await credentials()
        } catch is CancellationError {
          throw CancellationError()
        } catch let reason as CaptureFailure {
          throw reason
        } catch {
          throw CaptureFailure.keychain
        }
        guard let latest = current else { throw CaptureFailure.unconfigured }
        guard latest.repository == destination else { throw CaptureFailure.destinationChanged }
        guard latest.token == account.token else { throw CaptureFailure.authentication }
        try renew(claim, writing: writing)
      }
      if destination != claim.repository {
        if let stop = try await checkOriginalBranch(
          claim, bytes: bytes, client: client, account: account)
        {
          return stop
        }
        try renew(claim, repository: destination)
      }
      var entry = claim
      entry.repository = destination
      let note = InboxNote(entry: entry, bytes: bytes)
      let recheck = entry.state == .conflicted || entry.attempts > 1
      if let info = entry.attachment, let path = entry.attachmentPath {
        if let stop = try await client.ensureAttachment(
          info, path: path, repository: entry.repository,
          account: account, local: payload(entry.id), existingNote: recheck ? note : nil)
        {
          return stop
        }
        try renew(entry, verified: true)
      }
      return try await client.saveNote(note, using: account, recheck: recheck)
    } catch let write as GitHubClient.UnverifiedWrite {
      do { try renew(claim, uncertain: true) } catch { return .unconfirmed }
      return .failed(write.reason)
    } catch let error as CaptureFailure { return .failed(error) } catch is CancellationError {
      return .unconfirmed
    } catch { return .failed(.keychain) }

  }

  /// The original branch may still exist after the default changes. Look for an earlier write
  /// there before creating the note on the new branch. Losing access also returns 404, so
  /// confirm the repository first.
  private func checkOriginalBranch(
    _ claim: QueueEntry, bytes: Data, client: GitHubClient, account: GitHubAccount
  ) async throws -> SaveOutcome? {
    let current = account.repository
    guard current.branch != claim.repository.branch, claim.remotePossible != false else {
      return nil
    }
    var previous = claim
    previous.repository = Repository(
      id: current.id, fullName: current.fullName, branch: claim.repository.branch)
    _ = try await client.connect(repository: current, token: account.token)
    try renew(claim, repository: previous.repository)
    let found = try await client.inspect(
      InboxNote(entry: previous, bytes: bytes), token: account.token)
    try Task.checkCancellation()
    switch found {
    case .matches:
      guard let info = claim.attachment, let path = claim.attachmentPath else {
        return .saved(commit: nil)
      }
      // Saving deletes the local file. A note alone does not prove its attachment survived.
      switch try await client.inspectAttachment(
        info, path: path, repository: previous.repository, token: account.token)
      {
      case .matches: return .saved(commit: nil)
      case .different, .missing: return .conflict
      case .unknown: return .failed(.unavailable)
      }
    case .different: return .conflict
    case .unknown: return .failed(.unavailable)
    case .missing: return nil
    }
  }
}

extension CaptureQueue {
  public enum DiscardResult: Sendable { case blocked, removed, cleanupPending }

  /// Revalidate the confirmation against other processes before removing this device’s copy.
  public func discard(_ selected: QueueEntry) throws -> DiscardResult {
    try locked {
      let current = try read(selected.id)
      guard current.canDiscard(at: Date()), current.isUnsent || !selected.isUnsent,
        current.created == selected.created,
        current.repository == selected.repository, current.bytes != nil
      else { return .blocked }
      // A discarded record cannot be claimed. A crash here leaves at most an orphan
      // blob, collectible by cleanAbandonedFiles, never a live entry without its file.
      try FileManager.default.removeItem(at: file(current.id))
      if current.attachment != nil {
        let removed = payload(current.id).withUnsafeFileSystemRepresentation { path in
          guard let path else { return false }
          return unlink(path) == 0 || errno == ENOENT
        }
        if !removed { return .cleanupPending }
      }
      return .removed
    }
  }

  /// Only forget receipts visible when the user chose Clear. Pending work may finish meanwhile.
  public func clearCompleted(ids: [UUID]) throws {
    for id in ids {
      try locked {
        guard FileManager.default.fileExists(atPath: file(id).path),
          try read(id).state == .saved
        else { return }
        if FileManager.default.fileExists(atPath: payload(id).path) {
          try FileManager.default.removeItem(at: payload(id))
        }
        try FileManager.default.removeItem(at: file(id))
      }
    }
  }
}
