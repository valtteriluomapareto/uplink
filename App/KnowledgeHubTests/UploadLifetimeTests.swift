import Foundation
import Testing
import Synchronization
@testable import KnowledgeHub
@testable import KnowledgeHubCore

private let repo = Repository(id: 7, fullName: "ava/notes", branch: "main")

private actor UploadFixture: AccountStore {
  private var account: GitHubAccount? = GitHubAccount(repository: repo, token: "fixture")
  let started = AsyncStream<Void>.makeStream()
  let release = AsyncStream<Void>.makeStream()
  let bytes = Data(count: 1_000_001)
  private var assets: Set<String> = []
  private(set) var assetWrites = 0
  private(set) var noteWrites = 0
  private(set) var cancelled = false
  private var writing = 0
  private(set) var mostWrites = 0
  private var races: (asset: Int, note: Int)

  /// GitHub answers 409, without writing, to the first PUTs of each kind.
  init(assetRaces: Int = 0, noteRaces: Int = 0) { races = (assetRaces, noteRaces) }

  func read() -> GitHubAccount? { account }
  func remove() { account = nil }
  func store(_ account: GitHubAccount, ifCurrent: @Sendable () throws -> Void) throws {
    try ifCurrent()
    self.account = account
  }

  func respond(_ request: URLRequest) async throws -> GitHubClient.Response {
    let path = request.url?.path ?? ""
    let write = request.httpMethod == "PUT"
    if path.contains("/inbox/assets/") {
      if !write {
        return !assets.contains(path)
          ? .init(status: 404, data: Data()) : .init(status: 200, data: bytes)
      }
      assetWrites += 1
      writing += 1
      mostWrites = max(mostWrites, writing)
      defer { writing -= 1 }
      if races.asset > 0 {
        races.asset -= 1
        return .init(status: 409, data: Data())
      }
      assets.insert(path)
      started.continuation.yield()
      for await _ in release.stream { break }
      cancelled = Task.isCancelled
      try Task.checkCancellation()
      return .init(status: 201, data: Data())
    }
    if write {
      noteWrites += 1
      if races.note > 0 {
        races.note -= 1
        return .init(status: 409, data: Data())
      }
      let filename = path.components(separatedBy: "/contents/").last ?? ""
      let receipt = """
        {"content":{"path":"\(filename)"},"commit":{"sha":"\(String(repeating: "a", count: 40))"}}
        """
      return .init(status: 201, data: Data(receipt.utf8))
    }
    if path.hasSuffix(".md") { return .init(status: 404, data: Data()) }
    let metadata =
      #"{"id":7,"full_name":"ava/notes","private":true,"visibility":"private","default_branch":"main"}"#
    let second =
      #"{"id":8,"full_name":"ava/other","private":true,"visibility":"private","default_branch":"main"}"#
    let response =
      switch path {
      case "/user/repos": "[\(metadata),\(second)]"
      case "/repos/ava/other": second
      default: metadata
      }
    return .init(status: 200, data: Data(response.utf8))
  }
}

struct UploadLifetimeTests {
  enum Action: CaseIterable {
    case activation, periodic, directSave, disconnect, replaceToken, changeRepository
  }

  @Test(.timeLimit(.minutes(1)), arguments: Action.allCases)
  func suspendedAttachment(action: Action) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: folder)
    let fixture = UploadFixture()
    defer { fixture.release.continuation.finish() }
    let file = folder.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    let note = try InboxNote(
      capture: Capture(attachment: try queue.stage(file, as: .file)), repository: repo,
      created: Date(timeIntervalSince1970: 1))
    let next = try InboxNote(capture: Capture(text: "next"), repository: repo)
    let service = InboxService(
      keychain: fixture, client: GitHubClient { try await fixture.respond($0) }, queue: queue)
    if action != .directSave { try queue.enqueue(note) }
    if action == .activation { try queue.enqueue(next) }
    let owner = Task {
      if action == .directSave {
        _ = await service.submit(note, recheck: false)
      } else {
        await service.resume(onActivation: action != .periodic)
      }
    }
    for await _ in fixture.started.stream { break }
    switch action {
    case .activation, .periodic:
      owner.cancel()
      if action == .periodic {
        // A paused arrival needs the activation that occurs while the PUT is busy.
        try queue.enqueue(next)
        let claim = try #require(try queue.claim(next.id, now: Date()))
        #expect(try queue.finish(claim, outcome: .failed(.authentication)))
      }
      await service.resume(onActivation: true)
      let waiter = Task { await service.deliver(note.id) }
      waiter.cancel()
      fixture.release.continuation.finish()
      _ = await waiter.value
    case .directSave: owner.cancel()
    case .disconnect: try await service.disconnect()
    case .replaceToken, .changeRepository:
      let choices = try await service.discover(token: action == .replaceToken ? "replacement" : nil)
      let selected =
        action == .replaceToken ? repo : Repository(id: 8, fullName: "ava/other", branch: "main")
      _ = try await service.connect(selected, from: choices)
    }
    fixture.release.continuation.finish()
    await owner.value
    #expect(await fixture.assetWrites == 1)
    if action == .activation || action == .periodic {
      #expect(await !fixture.cancelled)
      #expect(try queue.entry(note.id).state == .saved)
      if action == .periodic {
        // Text at activation can finish before the scan is cancelled. Later work cannot.
        #expect(await fixture.noteWrites == 1)
        #expect(try queue.entry(next.id).attempts == 1)
      }
      await service.resume(onActivation: false)
      #expect(try queue.entry(next.id).state == .saved)
      #expect(await fixture.noteWrites == 2)
      #expect(await fixture.assetWrites == 1)
    } else {
      #expect(await fixture.cancelled)
      #expect(await fixture.noteWrites == 0)
      #expect(try queue.entry(note.id).state == .unconfirmed)
      if action == .disconnect {
        let choices = try await service.discover(token: "restored")
        _ = try await service.connect(repo, from: choices)
        _ = await service.deliver(note.id)
        #expect(try queue.entry(note.id).state == .saved)
        #expect(await fixture.assetWrites == 1)
        #expect(await fixture.noteWrites == 1)
      }
    }
  }
}

extension UploadLifetimeTests {
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func batchSendsOneFileAtATimeAndJoinsOnResume(throughShare: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let fixture = UploadFixture()
    defer { fixture.release.continuation.finish() }
    let file = dir.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    let files = try (0..<3).map { _ in try queue.stage(file, as: .file) }
    let service = InboxService(
      keychain: fixture, client: GitHubClient { try await fixture.respond($0) }, queue: queue)
    let origin = throughShare ? InboxService(queue: queue, fromExtension: true) : service
    let result = await origin.enqueueFiles(Capture(attachments: files), to: repo)
    #expect(result.ids.count == 3)
    let scheduler = Task { await service.resume(onActivation: true) }
    for await _ in fixture.started.stream { break }
    // A note saved from the editor does not wait for the file in front of it.
    let text = try InboxNote(capture: Capture(text: "quick"), repository: repo)
    guard case .saved = await service.submit(text, recheck: false) else {
      Issue.record("Text waited for a file")
      return
    }
    #expect(await fixture.assetWrites == 1)
    #expect(try queue.entries().count { $0.state == .uploading } == 1)
    scheduler.cancel()
    if !throughShare {
      let waiting = try #require(try queue.entries().first { $0.state == .queued })
      #expect(try await service.discard(waiting) == .removed)
    }
    fixture.release.continuation.finish()
    await scheduler.value
    if !throughShare {
      // The remaining records were scheduled when the batch was queued.
      for entry in try queue.entries() { _ = await service.deliver(entry.id, trigger: .scheduled) }
    }
    let entries = try queue.entries().filter { $0.id != text.id }
    #expect(entries.count == (throughShare ? 3 : 2))
    #expect(entries.allSatisfy { $0.state == .saved })
    #expect(await fixture.assetWrites == entries.count)
    #expect(await fixture.noteWrites == entries.count + 1)
    #expect(await fixture.mostWrites == 1)
  }
}

extension UploadLifetimeTests {
  @Test(.timeLimit(.minutes(1)))
  func leavingWhileTextSendsStillUploadsWaitingFiles() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let fixture = UploadFixture()
    fixture.release.continuation.finish()
    let text = try InboxNote(capture: Capture(text: "synthetic"), repository: repo)
    try queue.enqueue(text)
    let file = dir.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    let waiting = try InboxNote(
      capture: Capture(attachment: try queue.stage(file, as: .file)), repository: repo)
    try queue.enqueue(waiting)
    let sending = AsyncStream<Void>.makeStream()
    let hold = AsyncStream<Void>.makeStream()
    defer { hold.continuation.finish() }
    let service = InboxService(
      keychain: fixture,
      client: GitHubClient { request in
        if request.httpMethod == "PUT", request.url?.path.hasSuffix(text.path) == true {
          sending.continuation.yield()
          for await _ in hold.stream { break }
        }
        return try await fixture.respond(request)
      }, queue: queue)
    let scan = Task { await service.resume(onActivation: true) }
    for await _ in sending.stream { break }
    scan.cancel()
    hold.continuation.finish()
    await scan.value
    // Poll the record. Joining the upload would start it.
    while try queue.entry(waiting.id).state != .saved {
      try await Task.sleep(for: .milliseconds(50))
    }
    #expect(try queue.entry(text.id).state == .saved)
  }

  enum Race { case asset, note }

  /// The foreground scan stops in the background, so nothing here calls resume.
  @Test(.timeLimit(.minutes(1)), arguments: [(Race.asset, 1), (.note, 2)])
  func fileRetriesAfterBranchRaceWithoutAnotherScan(race: Race, count: Int) async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let assetRaces = race == .asset ? 1 : 0
    let noteRaces = race == .note ? 1 : 0
    let fixture = UploadFixture(assetRaces: assetRaces, noteRaces: noteRaces)
    fixture.release.continuation.finish()
    let file = dir.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    let files = try (0..<count).map { _ in try queue.stage(file, as: .file) }
    let service = InboxService(
      keychain: fixture, client: GitHubClient { try await fixture.respond($0) }, queue: queue)
    if count == 1 {
      // A single save reports its first result at once, then keeps trying.
      let note = try InboxNote(capture: Capture(attachment: files[0]), repository: repo)
      let expected: SaveOutcome = race == .asset ? .unconfirmed : .queued
      #expect(await service.submit(note, recheck: false) == expected)
    } else {
      let result = await service.enqueueFiles(Capture(attachments: files), to: repo)
      #expect(result.ids.count == count)
    }
    // Poll the records. Joining an upload could start the retry this test looks for.
    while try !queue.entries().allSatisfy({ $0.state == .saved }) {
      try await Task.sleep(for: .milliseconds(50))
    }
    #expect(await fixture.assetWrites == count + assetRaces)
    #expect(await fixture.noteWrites == count + noteRaces)
  }

  @Test(.timeLimit(.minutes(1)))
  func retryStopsForRateLimitsAndDiscardAndWakesForTheUser() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let fixture = UploadFixture()
    fixture.release.continuation.finish()
    let file = dir.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    func enqueue(attempts: Int = 0) throws -> UUID {
      let note = try InboxNote(
        capture: Capture(attachment: try queue.stage(file, as: .file)), repository: repo)
      try queue.enqueue(note)
      var entry = try queue.read(note.id)
      entry.attempts = attempts
      try queue.write(entry)
      return note.id
    }
    let status = Mutex(429)
    let calls = Mutex(0)
    let service = InboxService(
      keychain: fixture,
      client: GitHubClient { request in
        calls.withLock { $0 += 1 }
        let code = status.withLock { $0 }
        if code == 200 { return try await fixture.respond(request) }
        return .init(status: code, data: Data())
      }, queue: queue)
    // The time limit would catch a wait for the one-minute deadline.
    let limited = try enqueue()
    _ = await service.deliver(limited, trigger: .scheduled)
    #expect(try queue.entry(limited).reason == .rateLimited)
    #expect(calls.withLock { $0 } == 1)

    // The third attempt pauses for eight seconds. Discarding ends the pause.
    status.withLock { $0 = 503 }
    let dropped = try enqueue(attempts: 2)
    let dropping = Task { await service.deliver(dropped, trigger: .scheduled) }
    while try queue.entry(dropped).reason == nil { try await Task.sleep(for: .milliseconds(20)) }
    let end = try #require(try queue.entry(dropped).nextAttempt)
    #expect(try await service.discard(try queue.entry(dropped)) == .removed)
    _ = await dropping.value
    #expect(Date() < end)
    #expect(calls.withLock { $0 } == 2)

    // Tapping Retry during the same pause tries again at once.
    let retried = try enqueue(attempts: 2)
    let pausing = Task { await service.deliver(retried, trigger: .scheduled) }
    while try queue.entry(retried).reason == nil { try await Task.sleep(for: .milliseconds(20)) }
    let due = try #require(try queue.entry(retried).nextAttempt)
    // The record changes just before the upload starts its pause.
    try await Task.sleep(for: .milliseconds(500))
    status.withLock { $0 = 200 }
    #expect(await service.deliver(retried) == .saved(commit: String(repeating: "a", count: 40)))
    #expect(Date() < due)
    _ = await pausing.value
  }
}

extension UploadLifetimeTests {
  @Test func activityTracksVerifiedResultsAndIgnoresLateCallbacks() {
    var progress = UploadProgress()
    let first = UUID()
    let second = UUID()
    progress.begin(first)
    progress.begin(second)
    progress.update(first, percent: 100)
    progress.update(first, percent: 10)
    #expect(progress.completed == 99)
    progress.finish(first, outcome: .saved(commit: nil))
    progress.update(first, percent: 75)
    progress.finish(first, outcome: .unconfirmed)
    #expect(progress.completed == 100)
    #expect(!progress.finished)
    progress.update(second, percent: 90)
    progress.finish(second, outcome: .conflict)
    #expect(progress.completed == 190)
    #expect(progress.finished)
    #expect(progress.saved == 1)
    #expect(progress.interrupted == 1)
    #expect(progress.total == 2)
    #expect(progress.subtitle() == "1 of 2 saved")
    #expect(progress.subtitle(ended: true) == "1 of 2 saved · Open Uplink to finish")
    progress.begin(second)
    #expect(progress.completed == 190)
    progress.finish(second, outcome: .saved(commit: nil))
    #expect(progress.completed == 200)
    #expect(progress.total == 2)
    #expect(progress.saved == 2)
    #expect(progress.subtitle(ended: true) == "2 of 2 saved")
  }

  @Test func activityIsOnlyForLongerUploads() {
    var progress = UploadProgress()
    let small = UUID()
    let next = UUID()
    progress.begin(UUID())
    progress.begin(small, fileSize: 3_000_000)
    #expect(!progress.needsExtendedTime)
    progress.begin(next, fileSize: 1)
    #expect(progress.needsExtendedTime)
    progress.finish(small, outcome: .saved(commit: nil))
    #expect(!progress.needsExtendedTime)
    progress.begin(next, fileSize: 3_000_001)
    #expect(progress.needsExtendedTime)
    // iOS or the user can stop the activity while captures are still pending.
    #expect(progress.interrupted == 0)
    #expect(progress.subtitle(ended: true) == "1 of 3 saved · Open Uplink to finish")
  }

  @Test func continuingUploadKeepsItsProgress() {
    var progress = UploadProgress()
    let id = UUID()
    progress.begin(id, fileSize: 1)
    progress.update(id, percent: 40)
    progress.begin(id, fileSize: 1)
    #expect(progress.completed == 40)
    #expect(progress.total == 1)
  }
}

extension UploadLifetimeTests {
  @MainActor @Test(.timeLimit(.minutes(1)), arguments: [1, 3])
  func shareSavesLargeFilesWithoutOpeningApp(count: Int) async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let fixture = UploadFixture()
    fixture.release.continuation.finish()
    let file = dir.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    let files = try (0..<count).map { _ in try queue.stage(file, as: .file) }
    let service = InboxService(
      keychain: fixture, client: GitHubClient { try await fixture.respond($0) },
      queue: queue, fromExtension: true)
    let editor = CaptureEditor(draft: Capture(attachments: files), service: service)
    await editor.refresh()
    await editor.save()
    guard case .finished(.saved) = editor.session.state else {
      Issue.record("Share did not finish the upload")
      return
    }
    #expect(await fixture.assetWrites == count)
    #expect(await fixture.noteWrites == count)
    #expect(try queue.entries().count { $0.state == .saved } == count)
  }
}

extension UploadLifetimeTests {
  @MainActor @Test(.timeLimit(.minutes(1)))
  func closingShareRecoversInterruptedBatchWithoutDuplicateWrites() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let fixture = UploadFixture()
    defer { fixture.release.continuation.finish() }
    let file = dir.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    let files = try (0..<3).map { _ in try queue.stage(file, as: .file) }
    let requests = Mutex(0)
    let client = GitHubClient { try await fixture.respond($0) }
    let service = InboxService(
      keychain: fixture, client: client, queue: queue, fromExtension: true,
      scheduleRefresh: { requests.withLock { $0 += 1 } })
    let editor = CaptureEditor(draft: Capture(attachments: files), service: service)
    await editor.refresh()
    let saving = Task { await editor.save() }
    for await _ in fixture.started.stream { break }
    #expect(requests.withLock { $0 } == 1)
    #expect(await fixture.assetWrites == 1)
    #expect(editor.session.sendingFiles)
    #expect(!editor.protectShareDraft)
    editor.endShare()
    fixture.release.continuation.finish()
    await saving.value
    #expect(await fixture.noteWrites == 0)
    #expect(!editor.session.sendingFiles)
    let entries = try queue.entries()
    #expect(entries.count { $0.state == .queued } == 2)
    #expect(entries.count { $0.state == .unconfirmed } == 1)
    for item in entries {
      var pending = try queue.read(item.id)
      pending.nextAttempt = .distantPast
      try queue.write(pending)
    }
    let app = InboxService(keychain: fixture, client: client, queue: CaptureQueue(directory: dir))
    #expect(await app.refreshUnfinished())
    #expect(await app.refreshUnfinished())
    #expect(await fixture.assetWrites == 3)
    #expect(await fixture.noteWrites == 3)
    #expect(try queue.entries().allSatisfy { $0.state == .saved })
  }

  @Test(.timeLimit(.minutes(1)))
  func refreshSendsAnyUnfinishedCaptureButLeavesOtherOwnersAlone() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let foreground = UploadFixture()
    let background = UploadFixture()
    defer {
      foreground.release.continuation.finish()
      background.release.continuation.finish()
    }
    let file = dir.appending(path: "synthetic.csv")
    let large = dir.appending(path: "large.csv")
    try foreground.bytes.write(to: file)
    try Data(count: AttachmentInfo.limit + 1).write(to: large)
    func enqueue(_ url: URL? = nil) throws -> UUID {
      let staged = try url.map { try queue.stage($0, as: .file, allowLarge: true) }
      let draft = staged.map { Capture(attachment: $0) } ?? Capture(text: "synthetic")
      let note = try InboxNote(capture: draft, repository: repo)
      try queue.enqueue(note)
      return note.id
    }
    let oversized = try enqueue(large)
    let held = try enqueue(file)
    let work = try enqueue(file)
    let behind = try enqueue(file)
    let paused = try enqueue(file)
    let claim = try #require(try queue.claim(paused, now: Date()))
    #expect(try queue.finish(claim, outcome: .failed(.authentication)))
    let deferred = try enqueue(file)
    var later = try queue.read(deferred)
    later.nextAttempt = .distantFuture
    try queue.write(later)
    let text = try enqueue()
    // Share runs in its own process and holds a claim on one file.
    let share = InboxService(
      keychain: foreground, client: GitHubClient { try await foreground.respond($0) },
      queue: queue, fromExtension: true)
    let saving = Task { await share.sendInTurn([held]) }
    for await _ in foreground.started.stream { break }
    let requests = Mutex(0)
    let app = InboxService(
      keychain: background, client: GitHubClient { try await background.respond($0) },
      queue: queue, scheduleRefresh: { requests.withLock { $0 += 1 } })
    let refreshing = Task { await app.refreshUnfinished() }
    for await _ in background.started.stream { break }
    // The smallest capture went first. The app's own files need no mark from Share.
    #expect(try queue.entry(text).state == .saved)
    // The next pass is already requested if iOS ends the app during this one.
    #expect(requests.withLock { $0 } == 1)
    refreshing.cancel()
    background.release.continuation.finish()
    #expect(await !refreshing.value)
    #expect(requests.withLock { $0 } == 1)
    #expect(try queue.entry(work).state == .unconfirmed)
    #expect(try queue.entry(behind).attempts == 0)
    #expect(try queue.entry(held).state == .uploading)
    #expect(try queue.entry(deferred).attempts == 0)
    #expect(try queue.entry(paused).attempts == 1)
    #expect(try queue.entry(oversized).attempts == 0)
    foreground.release.continuation.finish()
    #expect(await saving.value)
    #expect(try queue.entry(held).state == .saved)
    #expect(await foreground.noteWrites == 1)
    #expect(await background.noteWrites == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func refreshIsRequestedOnlyWhileItCanHelp() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let fixture = UploadFixture()
    defer { fixture.release.continuation.finish() }
    let requests = Mutex(0)
    let app = InboxService(
      keychain: fixture, client: GitHubClient { try await fixture.respond($0) }, queue: queue,
      scheduleRefresh: { requests.withLock { $0 += 1 } })
    app.requestRefresh()
    let large = dir.appending(path: "large.csv")
    try Data(count: AttachmentInfo.limit + 1).write(to: large)
    let oversized = try InboxNote(
      capture: Capture(attachment: try queue.stage(large, as: .file, allowLarge: true)),
      repository: repo)
    try queue.enqueue(oversized)
    app.requestRefresh()
    #expect(await app.refreshUnfinished())
    #expect(requests.withLock { $0 } == 0)

    // Share asks before it sends, because closing the sheet can end its process.
    let share = InboxService(
      keychain: fixture, client: GitHubClient { _ in throw CaptureFailure.offline }, queue: queue,
      fromExtension: true, scheduleRefresh: { requests.withLock { $0 += 1 } })
    let text = try InboxNote(capture: Capture(text: "synthetic"), repository: repo)
    #expect(await share.submit(text, recheck: false) == .queued)
    #expect(requests.withLock { $0 } == 1)
    app.requestRefresh()
    #expect(requests.withLock { $0 } == 2)

    // While the app sends a file, a pass still sends text and leaves other files for later.
    let file = dir.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    let files = try (0..<2).map { _ in try queue.stage(file, as: .file) }
    let result = await app.enqueueFiles(Capture(attachments: [files[0]]), to: repo)
    for await _ in fixture.started.stream { break }
    let waiting = try InboxNote(capture: Capture(attachment: files[1]), repository: repo)
    try queue.enqueue(waiting)
    var entry = try queue.read(text.id)
    entry.nextAttempt = .distantPast
    try queue.write(entry)
    #expect(await !app.refreshUnfinished())
    #expect(try queue.entry(text.id).state == .saved)
    #expect(try queue.entry(waiting.id).attempts == 0)
    #expect(requests.withLock { $0 } == 3)
    fixture.release.continuation.finish()
    for id in result.ids { _ = await app.deliver(id, trigger: .scheduled) }
    #expect(await app.refreshUnfinished())
    #expect(try queue.entry(waiting.id).state == .saved)
    #expect(requests.withLock { $0 } == 4)
    // The extra pass finds nothing to send, so the requests stop.
    #expect(await app.refreshUnfinished())
    #expect(requests.withLock { $0 } == 4)
  }
}

extension UploadLifetimeTests {
  @Test(.timeLimit(.minutes(1)))
  func refreshDrainsCoalescedSelectionsDespiteUnreadableReceipt() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let fixture = UploadFixture()
    fixture.release.continuation.finish()
    let file = dir.appending(path: "synthetic.csv")
    try Data([1]).write(to: file)
    let count = Capture.maximumFiles + 1
    for _ in 0..<count {
      let note = try InboxNote(
        capture: Capture(attachment: try queue.stage(file, as: .file)), repository: repo)
      try queue.enqueue(note)
    }
    try Data([0]).write(to: dir.appending(path: UUID().uuidString + ".plist"))
    let app = InboxService(
      keychain: fixture,
      client: GitHubClient { request in
        if request.httpMethod == "GET", request.url?.path.contains("/inbox/assets/") == true {
          return .init(status: 200, data: Data([1]))
        }
        return try await fixture.respond(request)
      }, queue: queue)
    #expect(await !app.refreshUnfinished())
    #expect(await fixture.noteWrites == count)
    #expect(try queue.entries().count { $0.state == .saved } == count)
  }
}

extension UploadLifetimeTests {
  @Test(.timeLimit(.minutes(1)))
  func cancellingScanDuringReportLeavesFilesQueued() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let fixture = UploadFixture()
    fixture.release.continuation.finish()
    let file = dir.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    let note = try InboxNote(
      capture: Capture(attachment: try queue.stage(file, as: .file)), repository: repo)
    try queue.enqueue(note)
    let service = InboxService(
      keychain: fixture, client: GitHubClient { try await fixture.respond($0) }, queue: queue)

    let scan = Task {
      await service.resume(onActivation: true) { update in
        if case .scanned = update { withUnsafeCurrentTask { $0?.cancel() } }
      }
    }
    await scan.value
    #expect(scan.isCancelled)
    #expect(await fixture.assetWrites == 0)
    #expect(try queue.entry(note.id).state == .queued)
    await service.resume(onActivation: true)
    #expect(try queue.entry(note.id).state == .saved)
  }

  @Test(.timeLimit(.minutes(1)))
  func repeatedRefreshExpirationGivesWaitingFileATurn() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let fixture = UploadFixture()
    fixture.release.continuation.finish()
    let file = dir.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    let waiting = try InboxNote(
      capture: Capture(attachment: try queue.stage(file, as: .file)), repository: repo)
    try queue.enqueue(waiting)
    let text = try InboxNote(capture: Capture(text: "slow"), repository: repo)
    try queue.enqueue(text)
    let service = InboxService(
      keychain: fixture,
      client: GitHubClient { request in
        // Every refresh expires during the same note write.
        if request.httpMethod == "PUT", request.url?.path.hasSuffix(text.path) == true {
          withUnsafeCurrentTask { $0?.cancel() }
          throw CancellationError()
        }
        return try await fixture.respond(request)
      }, queue: queue)

    let first = Task { await service.refreshUnfinished() }
    #expect(await !first.value)
    #expect(first.isCancelled)
    #expect(try queue.entry(waiting.id).attempts == 0)
    var retry = try queue.read(text.id)
    retry.nextAttempt = Date(timeIntervalSinceNow: -1)
    try queue.write(retry)
    let second = Task { await service.refreshUnfinished() }
    #expect(await !second.value)
    #expect(second.isCancelled)
    #expect(try queue.entry(waiting.id).state == .saved)
    #expect(try queue.entry(text.id).attempts == 2)
  }

  @Test(.timeLimit(.minutes(1)))
  func offlineAttemptsDoNotPutNoteBehindSlowFile() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let fixture = UploadFixture()
    // Uplink retried this note many times while it was open and offline.
    let text = try InboxNote(capture: Capture(text: "offline"), repository: repo)
    try queue.enqueue(text)
    var tried = try queue.read(text.id)
    tried.attempts = 8
    tried.nextAttempt = Date(timeIntervalSinceNow: -60)
    try queue.write(tried)
    let file = dir.appending(path: "synthetic.csv")
    try fixture.bytes.write(to: file)
    let slow = try InboxNote(
      capture: Capture(attachment: try queue.stage(file, as: .file)), repository: repo)
    try queue.enqueue(slow)
    let uploading = AsyncStream<Void>.makeStream()
    let service = InboxService(
      keychain: fixture,
      client: GitHubClient { request in
        // The file never finishes before the refresh expires.
        if request.httpMethod == "PUT", request.url?.path.contains("/inbox/assets/") == true {
          uploading.continuation.yield()
          try await Task.sleep(for: .seconds(60))
        }
        return try await fixture.respond(request)
      }, queue: queue)
    var uploads = uploading.stream.makeAsyncIterator()

    let first = Task { await service.refreshUnfinished() }
    _ = await uploads.next()
    first.cancel()
    #expect(await !first.value)
    #expect(try queue.entry(text.id).attempts == 8)
    var retry = try queue.read(slow.id)
    retry.nextAttempt = Date(timeIntervalSinceNow: -1)
    try queue.write(retry)

    let second = Task { await service.refreshUnfinished() }
    _ = await uploads.next()
    second.cancel()
    #expect(await !second.value)
    #expect(try queue.entry(text.id).state == .saved)
    #expect(try queue.entry(slow.id).attempts == 2)
  }
}

extension UploadLifetimeTests {
  @MainActor @Test(arguments: [false, true])
  func discardRemovesWaitingAndInterruptedFiles(alreadyFinished: Bool) {
    let activity = UploadActivity()
    let kept = UUID()
    let dropped = UUID()
    activity.begin(kept, fileSize: 1, userInitiated: false) {}
    activity.begin(dropped, fileSize: 1, userInitiated: false) {}
    activity.update(dropped, percent: 45)
    if alreadyFinished { activity.finish(dropped, outcome: .unconfirmed) }
    activity.discard(dropped)
    activity.update(dropped, percent: 90)
    activity.finish(dropped, outcome: .queued)
    #expect(!activity.progress.needsExtendedTime)
    #expect(activity.progress.completed == 0)
    activity.finish(kept, outcome: .saved(commit: nil))
    #expect(activity.progress.finished)
    #expect(activity.progress.interrupted == 0)
    #expect(activity.progress.subtitle(ended: true) == "1 of 1 saved")
  }

  @MainActor @Test func discardLastFileIgnoresCancelledStart() async {
    let activity = UploadActivity()
    let id = UUID()
    activity.begin(id, fileSize: 4_000_000, userInitiated: false) {}
    activity.discard(id)
    let late = Task { @MainActor in
      withUnsafeCurrentTask { $0?.cancel() }
      activity.begin(id, fileSize: 4_000_000, userInitiated: false) {}
    }
    await late.value
    #expect(activity.progress.finished)
    #expect(activity.progress.total == 0)
    #expect(activity.progress.subtitle(ended: true) == "Upload discarded")
  }
}
