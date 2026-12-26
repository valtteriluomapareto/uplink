import Foundation
import KnowledgeHubCore
import Observation
import UIKit
import UniformTypeIdentifiers

@MainActor @Observable
final class CaptureEditor {
  private let original: Capture
  var draft: Capture
  var edited: Bool {
    draft.text != original.text || draft.comment != original.comment
      || draft.sharedText != original.sharedText
      || !draft.attachments.elementsEqual(original.attachments, by: { $0 === $1 })
  }
  /// Keep the field available after the user clears it.
  var hasSharedText: Bool { !original.sharedText.isEmpty }
  private(set) var session: SaveSession
  private(set) var repository: Repository?
  private(set) var readError = false
  let service: InboxService
  private(set) var loaded = false
  private(set) var hasHistory = false
  private(set) var uploads = UploadSummary()
  private(set) var picking: UUID?
  struct LinkReview: Identifiable {
    let id = UUID()
    let original: Capture
    let clean: Capture
    let destination: Repository
  }
  var linkReview: LinkReview?

  var protectShareDraft: Bool {
    Self.protectShareDraft(state: session.state, edited: edited)
  }

  static func protectShareDraft(state: SaveSession.State, edited: Bool) -> Bool {
    switch state {
    case .ready: edited
    case .saving: true
    case .finished: false
    }
  }

  func endShare() {
    session.cancel()
    for file in draft.attachments { file.discardDraft() }
  }

  var needsSetup: Bool {
    loaded && !readError && repository == nil && session.state == .ready && !edited
      && picking == nil
  }

  var offersCopy: Bool {
    guard draft.attachment == nil, linkReview == nil else { return false }
    switch session.state {
    case .ready where session.lastError != nil, .finished(.failed), .finished(.unconfirmed),
      .finished(.conflict):
      return (try? draft.validateLinkCredentials()) != nil
    default: return false
    }
  }

  // Let iOS expire only this item. A timer could clear a later copy from another app.
  static func recoveryOptions(at now: Date) -> [UIPasteboard.OptionsKey: Any] {
    [.localOnly: true, .expirationDate: now.addingTimeInterval(120)]
  }

  func copyMarkdown(to pasteboard: UIPasteboard) -> Bool {
    guard offersCopy else { return false }
    let text = draft.markdown
    guard !text.isEmpty else { return false }
    pasteboard.setItems(
      [[UTType.utf8PlainText.identifier: text]], options: Self.recoveryOptions(at: Date()))
    return true
  }

  @ObservationIgnored var importTask: Task<Void, Never>?

  func beginPicking() -> UUID {
    importTask?.cancel()
    let id = UUID()
    picking = id
    return id
  }

  func finishPicking(_ id: UUID, attachments: [StagedAttachment]) {
    guard id == picking else { return }
    importTask?.cancel()
    importTask = nil
    picking = nil
    guard session.state == .ready, !attachments.isEmpty else { return }
    replaceAttachments(attachments)
  }

  func removeAttachment(_ file: StagedAttachment) {
    guard session.state == .ready else { return }
    if let picking { finishPicking(picking, attachments: []) }
    replaceAttachments(draft.attachments.filter { $0 !== file })
  }

  private func replaceAttachments(_ files: [StagedAttachment]) {
    draft = Capture(
      text: draft.text, comment: draft.comment, sharedText: draft.sharedText,
      sourceURL: draft.sourceURL, attachments: files)
  }

  init(draft: Capture = Capture(), service: InboxService = .shared) {
    original = draft
    self.draft = draft
    self.service = service
    session = SaveSession(service: service)
  }

  /// A pending save keeps its own destination, even after settings change.
  var destination: Repository? { session.destination ?? repository }

  var canSave: Bool {
    session.state == .ready && !session.sendingFiles && picking == nil && repository != nil
      && (draft.attachment != nil
        || !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  func refresh() async {
    do {
      let current = try await service.destination()
      if current == nil && !service.fromExtension {
        if let snapshot = try? await service.snapshot() {
          updateUploads(.scanned(snapshot.entries, hasUnreadable: snapshot.hasUnreadable))
        } else {
          updateUploads(.unreadable)
        }
      }
      guard !Task.isCancelled else { return }
      loaded = true
      repository = current
      readError = false
    } catch {
      guard !Task.isCancelled else { return }
      loaded = true
      repository = nil
      readError = true
    }
  }

  func resumeUploads(onActivation: Bool) async {
    await service.resume(
      onActivation: onActivation, keeping: draft.attachments, report: updateUploads)
  }

  private func updateUploads(_ update: InboxService.UploadUpdate) {
    guard !Task.isCancelled else { return }
    switch update {
    case .scanned(let items, let unreadable):
      hasHistory = !items.isEmpty || unreadable
      var summary = UploadSummary()
      summary.hasUnreadable = unreadable
      for item in items {
        summary.update(item.id, state: item.state)
        session.reconcile(item)
      }
      uploads = summary
    case .cleared(let id): uploads.update(id, state: .saved)
    case .starting(let id):
      uploads.update(id, state: .uploading)
    case .finished(let item):
      uploads.update(item.id, state: item.state)
      session.reconcile(item)
    case .unreadable:
      hasHistory = true
      uploads.hasUnreadable = true
    }
  }

  func save() async {
    guard canSave, let repository, linkReview == nil, !Task.isCancelled else { return }
    do {
      if let clean = try draft.cleaningSensitiveLinks() {
        linkReview = LinkReview(original: draft, clean: clean, destination: repository)
        return
      }
    } catch {
      session.reject(error as? CaptureFailure ?? .invalidCapture)
      return
    }
    await submit(to: repository)
  }

  private func submit(to repository: Repository) async {
    guard draft.attachments.count > 1 else {
      await session.save(draft, to: repository)
      if service.fromExtension, service.demo == nil, draft.attachment?.info.requiresApp == true,
        session.state == .finished(.queued), let note = session.note
      {
        await session.sendSharedFiles([note.id], service: service)
      }
      return
    }
    let ids = await session.queueFiles(draft, to: repository, service: service)
    for id in ids { uploads.update(id, state: .queued) }
    if session.state == .ready, !ids.isEmpty {
      replaceAttachments(Array(draft.attachments.dropFirst(ids.count)))
    }
    if service.fromExtension, service.demo == nil, !ids.isEmpty {
      await session.sendSharedFiles(ids, service: service)
    }
  }

  func resolve(_ review: LinkReview, remove: Bool) async {
    guard review.id == linkReview?.id else { return }
    linkReview = nil
    guard !Task.isCancelled, canSave, repository == review.destination,
      draft.text == review.original.text, draft.comment == review.original.comment,
      draft.sharedText == review.original.sharedText,
      draft.sourceURL == review.original.sourceURL,
      draft.attachments.elementsEqual(review.original.attachments, by: { $0 === $1 })
    else { return }
    if remove { draft = review.clean }
    await submit(to: review.destination)
  }

  func discarded(_ id: UUID) {
    if session.note?.id == id || session.batchIDs.contains(id) { startOver() }
    uploads.update(id, state: .saved)
  }

  func startOver() {
    guard case .finished(let outcome) = session.state else { return }
    // A direct save can finish between two scheduling scans.
    if let id = session.note?.id {
      switch outcome {
      case .saved: uploads.update(id, state: .saved)
      case .queued: uploads.update(id, state: .queued)
      case .conflict, .failed, .unconfirmed: uploads.update(id, state: .unconfirmed)
      }
    }
    session = SaveSession(service: service)
    draft = Capture()
  }
}
