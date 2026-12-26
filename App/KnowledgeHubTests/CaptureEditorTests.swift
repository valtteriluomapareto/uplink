import Foundation
@testable import KnowledgeHubCore
import Testing
import UIKit
@testable import KnowledgeHub

@MainActor
struct CaptureEditorTests {
  let repo = Repository(id: 1, fullName: "alex/fieldnotes", branch: "main")

  @Test func settingsChangeKeepsOriginalAttemptAndNewCaptureResetsSource() async throws {
    let store = AccountKeychain(service: "test-\(UUID())")
    try await store.store(GitHubAccount(repository: repo, token: "fixture"))
    let source = try #require(URL(string: "https://example.org/bike"))
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let service = InboxService(
      keychain: store,
      client: GitHubClient { _ in
        throw URLError(.notConnectedToInternet)
      }, queue: CaptureQueue(directory: folder))
    let editor = CaptureEditor(
      draft: Capture(text: source.absoluteString, sourceURL: source), service: service)
    await editor.refresh()
    #expect(!editor.edited)
    editor.draft.comment = "Added"
    #expect(editor.edited)
    editor.draft.text = "Edited body"
    editor.draft.comment = "For later"
    await editor.save()
    let original = try #require(editor.session.note)
    #expect(String(decoding: original.bytes, as: UTF8.self).contains(source.absoluteString))
    #expect(editor.session.state == .finished(.queued))
    #expect(!editor.offersCopy)
    let other = Repository(id: 2, fullName: "alex/books", branch: "other")
    try await store.store(GitHubAccount(repository: other, token: "fixture"))
    await editor.refresh()
    #expect(editor.repository == other)
    #expect(editor.destination == repo)
    #expect(editor.draft.markdown == "Edited body\n\nFor later")
    await editor.session.retry()
    #expect(editor.session.state == .finished(.failed(.destinationChanged)))
    #expect(editor.offersCopy)
    #expect(editor.session.note?.path == original.path)
    editor.startOver()
    #expect(editor.session.state == .ready)
    #expect(editor.destination == other)
    #expect(editor.draft.sourceURL == nil)
    #expect(editor.draft.markdown.isEmpty)
    editor.draft.comment = "Copy only"
    #expect(!editor.canSave)
    #expect(editor.draft.markdown == "Copy only")
    editor.draft.text = "Next note"
    #expect(editor.canSave)
    await editor.save()
    #expect(editor.session.note?.repository == other)
    #expect(editor.session.note?.path != original.path)
    try await service.disconnect()
    await editor.refresh()
    #expect(editor.repository == nil)
  }

  @Test func setupFlowRequiresExplicitConfirmation() async throws {
    let store = AccountKeychain(service: "test-\(UUID())")
    let client = GitHubClient { request in
      let record =
        #"{"id":1,"full_name":"alex/fieldnotes","private":true,"visibility":"private","default_branch":"main"}"#
      let body = request.url?.path == "/user/repos" ? "[\(record)]" : record
      return .init(status: 200, data: Data(body.utf8))
    }
    let setup = RepositorySetup(
      repository: nil, service: InboxService(keychain: store, client: client))
    setup.token = "fixture"
    await setup.discover()
    #expect(setup.selection == repo)
    #expect(try await store.read() == nil)
    setup.editToken()
    #expect(setup.selection == nil)
    await setup.connect()
    #expect(try await store.read() == nil)
    setup.token = "replacement"
    await setup.discover()
    await setup.connect()
    #expect(setup.repository == repo)
    #expect(setup.token.isEmpty)
    #expect(try await store.read()?.token == "replacement")
    await setup.disconnect()
    #expect(setup.repository == nil)
    #expect(try await store.read() == nil)
  }
}

extension CaptureEditorTests {
  @Test func backDuringRepeatedLookupDoesNotReopenPicker() async throws {
    let (started, signal) = AsyncStream<Void>.makeStream()
    let (resume, release) = AsyncStream<Void>.makeStream()
    let client = GitHubClient { _ in
      signal.yield()
      for await _ in resume { break }
      return .init(status: 200, data: Data("[]".utf8))
    }
    let setup = RepositorySetup(repository: nil, service: InboxService(client: client))
    setup.token = "fixture"
    let task = Task { await setup.discover() }
    for await _ in started { break }
    await setup.discover()
    setup.back()
    release.finish()
    await task.value
    #expect(setup.page == .token)
    #expect(setup.choices == nil)
  }
}

extension CaptureEditorTests {
  @Test func replacementTokenStartsMaskedAfterBack() {
    let setup = RepositorySetup(repository: repo)
    setup.editToken()
    setup.revealed = true
    setup.token = "sample"
    setup.back()
    #expect(!setup.revealed)
    #expect(setup.token.isEmpty)
    setup.editToken()
    #expect(!setup.revealed)
  }
}

extension CaptureEditorTests {
  @Test func unavailableContainerKeepsEditableDraft() async throws {
    let store = AccountKeychain(service: "test-\(UUID())")
    try await store.store(GitHubAccount(repository: repo, token: "fixture"))
    let editor = CaptureEditor(
      draft: Capture(text: "Draft", comment: "Keep"),
      service: InboxService(
        keychain: store,
        client: GitHubClient { _ in
          Issue.record("Storage must succeed before any network request")
          throw CaptureFailure.offline
        }, queue: nil))
    await editor.refresh()
    await editor.save()
    #expect(editor.session.state == .ready)
    #expect(editor.session.lastError == .storage)
    #expect(editor.offersCopy)
    #expect(editor.draft.markdown == "Draft\n\nKeep")
    #expect(editor.canSave)
    try await store.remove()
  }
}

extension CaptureEditorTests {
  @Test func firstUseAndDisconnectedHistoryAreDistinct() async throws {
    let store = AccountKeychain(service: "test-\(UUID())")
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let queue = CaptureQueue(directory: folder)
    let service = InboxService(keychain: store, queue: queue)
    let editor = CaptureEditor(service: service)
    #expect(!editor.loaded)
    await editor.refresh()
    #expect(editor.needsSetup)
    #expect(!editor.hasHistory)
    #expect(!editor.offersCopy)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let unreadable = folder.appending(path: UUID().uuidString + ".plist")
    try Data().write(to: unreadable)
    await editor.refresh()
    #expect(editor.hasHistory)
    try queue.enqueue(InboxNote(capture: Capture(text: "Example"), repository: repo))
    let reopened = CaptureEditor(service: service)
    await reopened.refresh()
    #expect(reopened.needsSetup && reopened.hasHistory)
    try await store.store(GitHubAccount(repository: repo, token: "fixture"))
    await reopened.refresh()
    #expect(!reopened.needsSetup)
    reopened.draft.text = "Draft"
    try await store.remove()
    await reopened.refresh()
    #expect(!reopened.needsSetup)
    #expect(reopened.draft.text == "Draft")
    #expect(!reopened.canSave)
  }

  @Test func pickingAndRemovingKeepsTextAndIgnoresLateResults() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "pixel.png")
    let bytes = try #require(
      Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
      ))
    try bytes.write(to: file)
    let queue = CaptureQueue(directory: folder)
    let store = AccountKeychain(service: "test-\(UUID())")
    try await store.store(GitHubAccount(repository: repo, token: "fixture"))
    let editor = CaptureEditor(service: InboxService(keychain: store, queue: queue))
    await editor.refresh()
    try await store.remove()
    editor.draft.text = "Body"
    editor.draft.comment = "Comment"
    let previous = editor.beginPicking()
    let current = editor.beginPicking()
    let attachment = try await AttachmentPicker.stage(file, queue: queue)
    editor.finishPicking(current, attachments: [attachment])
    #expect(editor.draft.attachment === attachment)
    #expect(editor.draft.markdown == "Body\n\nComment")
    let replacement = editor.beginPicking()
    #expect(!editor.canSave)
    editor.finishPicking(replacement, attachments: [])
    #expect(editor.canSave)
    #expect(editor.draft.attachment === attachment)
    editor.removeAttachment(attachment)
    editor.finishPicking(replacement, attachments: [attachment])
    editor.finishPicking(previous, attachments: [attachment])
    #expect(editor.draft.attachment == nil)
    #expect(editor.draft.markdown == "Body\n\nComment")
  }
}

private struct LinkAccount: AccountStore {
  let repository: Repository
  func read() async throws -> GitHubAccount? {
    GitHubAccount(repository: repository, token: "fixture")
  }
  func store(_ account: GitHubAccount, ifCurrent: @Sendable () throws -> Void) async throws {
    Issue.record("Unexpected account write")
  }
  func remove() async throws { Issue.record("Unexpected account removal") }
}

extension CaptureEditorTests {
  @Test(arguments: [true, false]) func linkChoiceControlsEverySavedCopy(clean: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let queue = CaptureQueue(directory: dir)
    let source = try #require(URL(string: "https://example.org/view?x=a%26b&token=synthetic"))
    let service = InboxService(
      keychain: LinkAccount(repository: repo),
      client: GitHubClient { _ in
        throw URLError(.notConnectedToInternet)
      }, queue: queue)
    let editor = CaptureEditor(
      draft: Capture(text: source.absoluteString, comment: "Keep", sourceURL: source),
      service: service)
    await editor.refresh()
    await editor.save()
    let cancelled = try #require(editor.linkReview)
    editor.linkReview = nil
    await editor.resolve(cancelled, remove: true)
    #expect(editor.draft.sourceURL == source)
    #expect(try queue.entries().isEmpty)
    await editor.save()
    let stale = try #require(editor.linkReview)
    editor.draft.comment = "Revised"
    await editor.resolve(stale, remove: false)
    #expect(try queue.entries().isEmpty)
    await editor.save()
    let review = try #require(editor.linkReview)
    await editor.resolve(review, remove: clean)
    let note = try #require(editor.session.note)
    #expect(editor.session.state == .finished(.queued))
    let expected = clean ? "https://example.org/view?x=a%26b" : source.absoluteString
    #expect(editor.draft.sourceURL?.absoluteString == expected)
    #expect(editor.draft.markdown == expected + "\n\nRevised")
    let body = String(decoding: note.bytes, as: UTF8.self)
    #expect(body.contains("synthetic") == !clean)
    #expect(body.contains("source_url: \"\(expected)\""))
    await editor.session.retry()
    #expect(try queue.read(note.id).bytes == note.bytes)
    #expect(try queue.entries().count == 1)
  }

  @Test func editingSharedTextNeedsAFreshReview() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let queue = CaptureQueue(directory: dir)
    let source = try #require(URL(string: "https://example.org/view?token=synthetic"))
    let editor = CaptureEditor(
      draft: Capture(text: source.absoluteString, sharedText: "Page title", sourceURL: source),
      service: InboxService(
        keychain: LinkAccount(repository: repo),
        client: GitHubClient { _ in throw URLError(.notConnectedToInternet) }, queue: queue))
    await editor.refresh()
    #expect(!editor.edited)
    await editor.save()
    let stale = try #require(editor.linkReview)
    editor.draft.sharedText = ""
    #expect(editor.edited)
    #expect(editor.hasSharedText)
    await editor.resolve(stale, remove: true)
    #expect(try queue.entries().isEmpty)
    editor.draft.sharedText = "New title"
    await editor.save()
    await editor.resolve(try #require(editor.linkReview), remove: true)
    let note = try #require(editor.session.note)
    #expect(
      String(decoding: note.bytes, as: UTF8.self).hasSuffix(
        "\n\nNew title\n\n<https://example.org/view>\n"))
  }

  @Test func editedLinkRecoveryCopiesOnlyVisibleMarkdown() async throws {
    let source = try #require(URL(string: "https://example.org/notes?token=synthetic"))
    let editor = CaptureEditor(
      draft: Capture(text: source.absoluteString, comment: "    Keep this", sourceURL: source),
      service: InboxService(
        keychain: LinkAccount(repository: repo), queue: nil, fromExtension: true))
    await editor.refresh()
    editor.draft.text = "    Edited body"
    let board = UIPasteboard.withUniqueName()
    defer { UIPasteboard.remove(withName: board.name) }
    board.string = "Previous"
    #expect(!editor.copyMarkdown(to: board))
    await editor.save()
    let review = try #require(editor.linkReview)
    #expect(!editor.copyMarkdown(to: board))
    await editor.resolve(review, remove: true)
    #expect(editor.session.lastError == .storage)
    #expect(editor.draft.sourceURL?.absoluteString == "https://example.org/notes")
    let notice = try #require(editor.session.announcement)
    #expect(notice.take(ifVisible: true) == CaptureFailure.storage.inlineMessage)
    #expect(notice.take(ifVisible: true) == nil)
    #expect(board.string == "Previous")
    #expect(editor.copyMarkdown(to: board))
    #expect(board.string == "    Edited body\n\n    Keep this")
    // A previous storage error must not enable copying a new link during review.
    editor.draft.text = "https://example.org/next?token=sample"
    await editor.save()
    #expect(editor.linkReview != nil)
    #expect(!editor.copyMarkdown(to: board))
    #expect(board.string == "    Edited body\n\n    Keep this")

    let now = Date(timeIntervalSince1970: 1000)
    let options = CaptureEditor.recoveryOptions(at: now)
    #expect(options[.localOnly] as? Bool == true)
    #expect(options[.expirationDate] as? Date == now.addingTimeInterval(120))
  }

  @Test func credentialedInputNeverEnablesRecoveryCopy() async throws {
    let service = InboxService(
      keychain: LinkAccount(repository: repo),
      client: GitHubClient { _ in
        Issue.record("Unexpected network request")
        throw CaptureFailure.offline
      }, queue: nil)
    let editor = CaptureEditor(draft: Capture(text: "ordinary"), service: service)
    await editor.refresh()
    await editor.save()
    #expect(editor.offersCopy)
    editor.draft.text = "https://person@example.org/"
    #expect(!editor.offersCopy)
    await editor.save()
    #expect(editor.session.lastError == .linkCredentials)
    #expect(!editor.offersCopy)
    #expect(editor.session.note == nil)
  }
}

extension CaptureEditorTests {
  @Test func shareDismissalTracksUnsavedChanges() async throws {
    let service = InboxService(keychain: LinkAccount(repository: repo), queue: nil)
    let editor = CaptureEditor(draft: Capture(text: "Original"), service: service)
    await editor.refresh()
    #expect(!editor.protectShareDraft)
    editor.draft.comment = "Edit"
    #expect(editor.protectShareDraft)
    editor.draft.comment = ""
    #expect(!editor.protectShareDraft)
    editor.draft.text = "Changed"
    await editor.save()
    #expect(editor.session.lastError == .storage)
    #expect(editor.protectShareDraft)
    #expect(CaptureEditor.protectShareDraft(state: .saving, edited: false))
    #expect(!CaptureEditor.protectShareDraft(state: .finished(.unconfirmed), edited: true))
  }

  @Test(arguments: [true, false]) func dismissOnlyDeletesUnqueuedStage(enqueue: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let input = dir.appending(path: "fixture.csv")
    let bytes = Data(repeating: 65, count: 1_000_001)
    try bytes.write(to: input)
    let file = try queue.stage(input, as: .file)
    let service = InboxService(
      keychain: LinkAccount(repository: repo),
      client: GitHubClient { _ in throw CaptureFailure.offline }, queue: queue, fromExtension: true)
    let editor = CaptureEditor(draft: Capture(attachment: file), service: service)
    await editor.refresh()
    #expect(FileManager.default.fileExists(atPath: file.url.path))
    editor.draft.comment = "A note"
    editor.session.reject(.storage)
    #expect(!editor.offersCopy)
    if enqueue {
      await editor.save()
      #expect(editor.session.state == .finished(.queued))
      #expect(!editor.protectShareDraft)
    }
    editor.endShare()
    editor.endShare()
    #expect(!FileManager.default.fileExists(atPath: file.url.path))
    #expect(try Data(contentsOf: input) == bytes)
    if enqueue {
      let note = try #require(editor.session.note)
      #expect(try queue.read(note.id).bytes == note.bytes)
      #expect(try Data(contentsOf: queue.payload(note.id)) == bytes)
    } else {
      #expect(try queue.entries().isEmpty)
    }
  }
}

extension CaptureEditorTests {
  @Test(arguments: [true, false]) func historyDiscardsOnlyTheSelectedCapture(interrupted: Bool)
    async throws
  {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let input = dir.appending(path: "fixture.csv")
    try Data(repeating: 65, count: 1_000_001).write(to: input)
    let service = InboxService(
      keychain: LinkAccount(repository: repo),
      client: GitHubClient { _ in
        throw CaptureFailure.offline
      }, queue: queue, fromExtension: true)
    let editor = CaptureEditor(
      draft: Capture(attachment: try queue.stage(input, as: .file)), service: service)
    await editor.refresh()
    await editor.save()
    let history = CaptureHistory(service: service)
    await history.reload(editor.session)
    let selected = try #require(history.items.first)
    if interrupted {
      try FileManager.default.removeItem(at: queue.payload(selected.id))
      try FileManager.default.createDirectory(
        at: queue.payload(selected.id), withIntermediateDirectories: false)
    }
    let result = await history.discard(selected, session: editor.session)
    #expect(result == (interrupted ? .cleanupPending : .removed))
    editor.discarded(selected.id)
    #expect(editor.session.note == nil)
    #expect(editor.session.state == .ready)
    #expect(editor.uploads.title == nil)
    #expect(history.items.isEmpty)
    editor.draft.text = "Unrelated"
    editor.discarded(selected.id)
    #expect(editor.draft.text == "Unrelated")
    let reopened = CaptureEditor(service: service)
    await reopened.resumeUploads(onActivation: true)
    #expect(reopened.uploads.title == nil)
    #expect(try CaptureQueue(directory: dir).entries().isEmpty)
  }
}

private actor AssetServer {
  let bytes: Data
  var mayRead = false
  var blockedBeforeWrite: Bool
  private(set) var assetWrites = 0
  private(set) var noteWrites = 0
  init(bytes: Data, denied: Bool) {
    self.bytes = bytes
    blockedBeforeWrite = denied
  }

  func restore() { mayRead = true }

  func respond(_ request: URLRequest) throws -> GitHubClient.Response {
    let path = request.url?.path ?? ""
    if path == "/repos/alex/fieldnotes" {
      let repo =
        #"{"id":1,"private":true,"visibility":"private","full_name":"alex/fieldnotes","default_branch":"main"}"#
      return .init(status: 200, data: Data(repo.utf8))
    }
    if path.contains("/inbox/assets/") {
      if request.httpMethod == "PUT" {
        assetWrites += 1
        return .init(status: 201, data: Data())
      }
      if mayRead { return .init(status: 200, data: bytes) }
      return .init(status: blockedBeforeWrite || assetWrites > 0 ? 403 : 404, data: Data())
    }
    if request.httpMethod == "PUT" {
      noteWrites += 1
      let destination = String(path.dropFirst("/repos/alex/fieldnotes/contents/".count))
      let receipt = [
        "content": ["path": destination], "commit": ["sha": String(repeating: "a", count: 40)],
      ]
      return .init(status: 201, data: try JSONEncoder().encode(receipt))
    }
    return .init(status: 404, data: Data())
  }
}

extension CaptureEditorTests {
  @Test(arguments: [true, false], [true, false])
  func deniedAssetReadIsAccurateImmediately(sharing: Bool, beforeWrite: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let input = dir.appending(path: "fixture.csv")
    let bytes = Data("a,b\n1,2".utf8)
    try bytes.write(to: input)
    let server = AssetServer(bytes: bytes, denied: beforeWrite)
    let service = InboxService(
      keychain: LinkAccount(repository: repo),
      client: GitHubClient { try await server.respond($0) },
      queue: queue, fromExtension: sharing)
    let draft = Capture(attachment: try queue.stage(input, as: .file))
    let editor = CaptureEditor(draft: draft, service: service)
    await editor.refresh()
    await editor.save()
    let expected: SaveOutcome = beforeWrite ? .failed(.accessDenied) : .unconfirmed
    #expect(editor.session.state == .finished(expected))
    #expect(editor.session.lastError == .accessDenied)
    #expect(await server.assetWrites == (beforeWrite ? 0 : 1))
    #expect(await server.noteWrites == 0)
    let note = try #require(editor.session.note)
    editor.session.reconcile(try queue.entry(note.id))
    #expect(editor.session.state == .finished(expected))
    #expect(editor.session.lastError == .accessDenied)
    guard !beforeWrite else { return }
    await server.restore()
    await editor.session.retry()
    guard case .finished(.saved) = editor.session.state else {
      Issue.record("Expected original capture to finish")
      return
    }
    #expect(editor.session.note?.id == note.id)
    #expect(await server.assetWrites == 1)
    #expect(await server.noteWrites == 1)
  }
}

extension CaptureEditorTests {
  @Test func partialQueueFailureLeavesOnlyUnsavedFilesForRetry() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let url = dir.appending(path: "sample.bin")
    try Data([1, 2]).write(to: url)
    let files = try (0..<3).map { _ in try queue.stage(url, as: .file) }
    let service = InboxService(
      keychain: LinkAccount(repository: repo),
      client: GitHubClient { _ in throw CaptureFailure.offline }, queue: queue, fromExtension: true)
    let editor = CaptureEditor(
      draft: Capture(comment: "Same", attachments: files), service: service)
    await editor.refresh()
    files[1].discardDraft()
    await editor.save()
    #expect(editor.session.state == .ready)
    #expect(editor.session.lastError == .storage)
    #expect(editor.draft.attachments.count == 2)
    #expect(editor.draft.attachments.first === files[1])
    #expect(editor.draft.comment == "Same")
    let original = try #require(try queue.entries().first)
    try Data([1, 2]).write(to: files[1].url)
    await editor.save()
    #expect(editor.session.state == .finished(.queued))
    #expect(try queue.entries().count == 3)
    #expect(try queue.entry(original.id).state == .queued)
    for id in editor.session.batchIDs {
      #expect(editor.session.state == .finished(.queued))
      let claim = try #require(try queue.claim(id, now: Date()))
      #expect(try queue.finish(claim, outcome: .saved(commit: nil)))
      editor.session.reconcile(try queue.entry(id))
    }
    #expect(editor.session.state == .finished(.saved(commit: nil)))
  }
}
