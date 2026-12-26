import Foundation
import KnowledgeHubCore
import Observation

/// Presents one editor attempt. The queue retains committed work across dismissals.
@MainActor @Observable
final class SaveSession {
  private(set) var announcement: ResultAnnouncement?
  enum State: Equatable {
    case ready, saving, finished(SaveOutcome)
  }
  typealias Submit = @MainActor (InboxNote, Bool) async -> SaveOutcome

  private(set) var state = State.ready
  private(set) var checkingConflict = false
  private(set) var note: InboxNote?
  private var delivered: Repository?
  /// The queue record can follow a renamed repository. The submitted note cannot.
  var destination: Repository? { delivered ?? note?.repository }
  private(set) var lastError: CaptureFailure?
  private let submit: Submit
  private let readEntry: ((UUID) async throws -> QueueEntry)?
  private var active: Task<SaveOutcome, Never>?

  convenience init(service: InboxService) {
    self.init(readEntry: { try await service.entry($0) }) {
      await service.submit($0, recheck: $1)
    }
  }

  init(readEntry: ((UUID) async throws -> QueueEntry)? = nil, submit: @escaping Submit) {
    self.readEntry = readEntry
    self.submit = submit
  }

  func save(_ draft: Capture, to repository: Repository) async {
    guard state == .ready, !Task.isCancelled else { return }
    do {
      batchIDs = []
      let snapshot = try InboxNote(capture: draft, repository: repository)
      note = snapshot
      await run(snapshot, recheck: false)
    } catch {
      // The user can correct validation errors before a snapshot exists.
      reject(error as? CaptureFailure ?? .invalidCapture)
    }
  }

  private(set) var batchIDs: Set<UUID> = []
  private(set) var savedFiles: Set<UUID> = []
  var queuedFileCount: Int { batchIDs.count }

  func queueFiles(_ draft: Capture, to repository: Repository, service: InboxService) async
    -> [UUID]
  {
    guard state == .ready, !Task.isCancelled else { return [] }
    state = .saving
    lastError = nil
    announcement = nil
    let result = await service.enqueueFiles(draft, to: repository)
    batchIDs = Set(result.ids)
    if let error = result.error {
      state = .ready
      reject(error)
    } else {
      delivered = repository
      state = .finished(.queued)
      announcement = ResultAnnouncement(text: "Queued \(queuedFileCount) files on this iPhone")
    }
    return result.ids
  }

  func reject(_ reason: CaptureFailure) {
    guard state == .ready else { return }
    lastError = reason
    announcement = ResultAnnouncement(text: reason.inlineMessage)
  }

  func retry() async {
    guard let note, !Task.isCancelled else { return }
    switch state {
    case .finished(.queued), .finished(.failed), .finished(.unconfirmed), .finished(.conflict):
      await run(note, recheck: true)
    default: return
    }
  }

  func reconcile(_ entry: QueueEntry) {
    guard case .finished = state else { return }
    if entry.id == note?.id {
      apply(entry)
    } else if entry.state == .saved, batchIDs.contains(entry.id) {
      savedFiles.insert(entry.id)
      if savedFiles == batchIDs { state = .finished(.saved(commit: nil)) }
    }
  }

  private func apply(_ entry: QueueEntry) {
    lastError = entry.reason
    delivered = entry.repository
    if let outcome = entry.presentedOutcome { state = .finished(outcome) }
  }

  private var shareUpload: Task<Void, Never>?
  var sendingFiles: Bool { shareUpload != nil }

  func sendSharedFiles(_ ids: [UUID], service: InboxService) async {
    guard !Task.isCancelled, shareUpload == nil else { return }
    let task = Task {
      _ = await service.sendSharedFiles(ids) { [weak self] item in
        self?.reconcile(item)
      }
    }
    shareUpload = task
    defer { shareUpload = nil }
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    if !task.isCancelled, case .finished(let result) = state {
      announcement = ResultAnnouncement(save: result)
    }
  }

  func cancel() {
    shareUpload?.cancel()
    guard state == .saving else { return }
    active?.cancel()
  }

  private func run(_ note: InboxNote, recheck: Bool) async {
    checkingConflict = state == .finished(.conflict)
    defer { checkingConflict = false }
    let wasUnconfirmed = state == .finished(.unconfirmed)
    lastError = nil
    announcement = nil
    state = .saving
    let task = Task { [submit] in await submit(note, recheck) }
    active = task
    let result = await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    guard active == task else { return }
    active = nil
    // Only explicit attempts speak. The persisted state can differ from the network result.
    defer {
      if !Task.isCancelled, !task.isCancelled {
        if case .finished(let outcome) = state {
          announcement = ResultAnnouncement(
            save: outcome, demo: note.repository == DemoInbox.repository)
        } else if let lastError {
          announcement = ResultAnnouncement(text: lastError.inlineMessage)
        }
      }
    }
    if !recheck && result == .failed(.storage) {
      self.note = nil
      lastError = .storage
      state = .ready
      return
    }
    guard !task.isCancelled else {
      state = .finished(checkingConflict ? .conflict : .unconfirmed)
      return
    }
    // The durable entry carries the reason and any uncertainty together.
    // Read one entry before showing a result, including in the share extension.
    if case .saved = result {
      if let entry = try? await readEntry?(note.id) { delivered = entry.repository }
      state = .finished(result)
      return
    }
    if let readEntry {
      do {
        let entry = try await readEntry(note.id)
        if entry.state == .uploading {
          state = .finished(.unconfirmed)
        } else {
          apply(entry)
        }
      } catch {
        // Enqueue already succeeded. Never offer to create a fresh note here.
        state = .finished(.unconfirmed)
      }
      return
    }
    if case .failed(let reason) = result {
      lastError = reason
      // An unsuccessful check says nothing about a previous, possibly committed write.
      if wasUnconfirmed {
        state = .finished(.unconfirmed)
        return
      }
    }
    state = .finished(result)
  }
}

extension QueueEntry {
  var presentedOutcome: SaveOutcome? {
    switch state {
    case .saved: .saved(commit: nil)
    case .queued: .queued
    case .conflicted: .conflict
    case .paused, .failed: uncertain ? .unconfirmed : .failed(reason ?? .unavailable)
    case .unconfirmed: .unconfirmed
    case .uploading: nil
    }
  }
}
