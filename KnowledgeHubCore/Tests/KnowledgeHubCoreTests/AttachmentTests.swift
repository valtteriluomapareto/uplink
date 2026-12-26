import CoreGraphics
import Foundation
import Testing
@testable import KnowledgeHubCore

private let repo = Repository(id: 9, fullName: "sample/inbox", branch: "main")
private let metadata =
  #"{"id":9,"full_name":"sample/inbox","default_branch":"main","private":true,"visibility":"private"}"#
private let sample =
  Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  ) ?? Data()

private actor Files {
  var content: [String: Data] = [:]
  var writes: [String] = []
  var dropReplies = Set<String>()
  var failRead = Set<String>()
  var denyNextVerification = false
  func denyVerification() { denyNextVerification = true }
  var corrupt = false
  var changeAfterFile = false

  func lose(_ path: String) { dropReplies.insert(path) }
  func replace(_ path: String, with data: Data?) { content[path] = data }
  func corruptUpload() { corrupt = true }
  func switchAfterUpload() { changeAfterFile = true }

  func respond(_ request: URLRequest) throws -> GitHubClient.Response {
    let path = try #require(request.url?.path)
    if path == "/repos/sample/inbox" {
      let body =
        changeAfterFile && !writes.isEmpty
        ? metadata.replacingOccurrences(of: "true", with: "false") : metadata
      return .init(status: 200, data: Data(body.utf8))
    }
    let file = String(path.dropFirst("/repos/sample/inbox/contents/".count))
    if request.httpMethod == "PUT" {
      let body = try #require(request.httpBody)
      let fields = try JSONDecoder().decode([String: String].self, from: body)
      #expect(fields["sha"] == nil)
      #expect(fields["branch"] == "main")
      #expect(content[file] == nil)
      let encoded = try #require(fields["content"])
      content[file] = corrupt ? Data("other".utf8) : Data(base64Encoded: encoded)
      writes.append(file)
      if dropReplies.remove(file) != nil {
        failRead.insert(file)
        throw URLError(.timedOut)
      }
      let reply = """
        {"content":{"path":"\(file)"},"commit":{"sha":"\(String(repeating:"a",count:40))"}}
        """
      return .init(status: 201, data: Data(reply.utf8))
    }
    #expect(request.url?.query == "ref=main")
    if failRead.remove(file) != nil { throw URLError(.timedOut) }
    guard let bytes = content[file] else { return .init(status: 404, data: Data()) }
    if denyNextVerification {
      denyNextVerification = false
      return .init(status: 403, data: Data())
    }
    if !file.hasPrefix("inbox/assets/") {
      let reply = """
        {"path":"\(file)","type":"file","encoding":"base64","content":"\(bytes.base64EncodedString())"}
        """
      return .init(status: 200, data: Data(reply.utf8))
    }
    #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.raw+json")
    return .init(status: 200, data: bytes)
  }
  nonisolated var client: GitHubClient { GitHubClient { try await self.respond($0) } }
}

struct AttachmentTests {
  let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  var queue: CaptureQueue { CaptureQueue(directory: folder) }
  private let server = Files()
  func clean() { try? FileManager.default.removeItem(at: folder) }
  func stage(_ data: Data = sample) throws -> StagedAttachment {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: "input.png")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try queue.stage(url, as: .png)
  }
  func enqueue(_ data: Data = sample) throws -> InboxNote {
    let attachment = try stage(data)
    let note = try InboxNote(
      capture: Capture(comment: "Original", attachment: attachment), repository: repo)
    try queue.enqueue(note)
    return note
  }
  func deliver(_ id: UUID) async -> SaveOutcome {
    await queue.deliver(id, client: server.client) {
      GitHubAccount(repository: repo, token: "fixture")
    }
  }
  func path(_ note: InboxNote) -> String { "inbox/assets/\(note.id.uuidString.lowercased()).png" }

  @Test func validatesBoundariesAndPreservesAttachmentOnlyDraft() throws {
    defer { clean() }
    for count in [1_000_000, 1_000_001, 9_999_999, 10_000_000] {
      let data = sample + Data(repeating: 0, count: count - sample.count)
      let staged = try stage(data)
      #expect(staged.info.size == count)
      #expect(staged.info.requiresApp == (count > 1_000_000))
      let note = try InboxNote(capture: Capture(attachment: staged), repository: repo)
      #expect(
        String(decoding: note.bytes, as: UTF8.self).contains(
          "](assets/\(note.id.uuidString.lowercased()).png)"))
    }
    #expect(throws: CaptureFailure.attachmentTooLarge) { try stage(Data(count: 10_000_001)) }
    #expect(throws: CaptureFailure.invalidAttachment) { try stage(Data()) }
    #expect(try stage(Data("fake".utf8)).info.kind == .file)
  }

  @Test func lostResponsesResumeAtSamePaths() async throws {
    defer { clean() }
    let note = try enqueue(sample + Data(count: 1_000_001))
    await server.lose(path(note))
    await server.lose(note.path)
    #expect(await deliver(note.id) == .unconfirmed)
    #expect(await server.writes == [path(note)])
    #expect(await deliver(note.id) == .unconfirmed)
    #expect(try queue.read(note.id).attachmentVerified == true)
    #expect(await deliver(note.id) == .saved(commit: nil))
    #expect(await server.writes == [path(note), note.path])
    #expect(await server.content[note.path] == note.bytes)
    #expect(await server.content[path(note)] == sample + Data(count: 1_000_001))
    #expect(String(decoding: note.bytes, as: UTF8.self).hasSuffix("\n\nOriginal\n"))
    #expect(!FileManager.default.fileExists(atPath: queue.payload(note.id).path))
  }

  @Test func mismatchedBytesAfter201BlockNote() async throws {
    defer { clean() }
    let note = try enqueue()
    await server.corruptUpload()
    #expect(await deliver(note.id) == .conflict)
    #expect(await server.writes == [path(note)])
    #expect(FileManager.default.fileExists(atPath: queue.payload(note.id).path))
  }

  @Test func changedVisibilityBetweenWritesStopsPublication() async throws {
    defer { clean() }
    let note = try enqueue()
    await server.switchAfterUpload()
    #expect(await deliver(note.id) == .failed(.unsafeDestination))
    #expect(await server.writes == [path(note)])
  }

  @Test func replacedOrMissingAttachmentDoesNotPublishWithoutProof() async throws {
    defer { clean() }
    let note = try enqueue()
    await server.lose(path(note))
    _ = await deliver(note.id)
    await server.replace(path(note), with: nil)
    try FileManager.default.removeItem(at: queue.payload(note.id))
    #expect(await deliver(note.id) == .failed(.missingAttachment))
    await server.replace(path(note), with: Data("other".utf8))
    #expect(await deliver(note.id) == .conflict)
    #expect(await server.writes == [path(note)])
  }

  @Test func missingRemoteCanBeRestoredFromProtectedCopy() async throws {
    defer { clean() }
    let note = try enqueue()
    await server.lose(path(note))
    _ = await deliver(note.id)
    await server.replace(path(note), with: nil)
    guard case .saved = await deliver(note.id) else {
      Issue.record("Expected save")
      return
    }
    #expect(await server.writes == [path(note), path(note), note.path])
  }
}

extension AttachmentTests {
  @Test(arguments: [AttachmentInfo.Kind.jpeg, .heic, .png, .pdf])
  func originalFileAndRelativeLink(_ kind: AttachmentInfo.Kind) async throws {
    defer { clean() }
    let bytes: Data
    if kind == .pdf {
      let output = NSMutableData()
      let consumer = try #require(CGDataConsumer(data: output))
      var box = CGRect(x: 0, y: 0, width: 64, height: 64)
      let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
      pdf.beginPDFPage(nil)
      pdf.fill(box)
      pdf.endPDFPage()
      pdf.closePDF()
      bytes = output as Data
    } else if kind == .png {
      bytes = sample
    } else {
      // Synthetic 64x64 squares. CI runners need only an image reader, not an HEIC encoder.
      let fixture = try #require(
        Bundle.module.url(
          forResource: "fixture", withExtension: kind.rawValue, subdirectory: "Fixtures"))
      bytes = try Data(contentsOf: fixture)
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let suffix = kind == .pdf ? "pdf" : kind == .jpeg ? "png" : "jpg"
    let url = folder.appending(path: "source." + suffix)
    try bytes.write(to: url)
    let staged = try queue.stage(url, as: .file)
    #expect(staged.info.kind == kind)
    #expect(staged.info.matches(bytes))
    let note = try InboxNote(capture: Capture(attachment: staged), repository: repo)
    try queue.enqueue(note)
    let relative = "assets/\(note.id.uuidString.lowercased()).\(kind.rawValue)"
    #expect(String(decoding: note.bytes, as: UTF8.self).contains("](\(relative))"))
    let asset = "inbox/" + relative
    #expect(try queue.read(note.id).attachmentPath == asset)
    await server.lose(asset)
    #expect(await deliver(note.id) == .unconfirmed)
    _ = await deliver(note.id)
    #expect(await server.writes == [asset, note.path])
    #expect(await server.content[asset] == bytes)
    #expect(await server.content[note.path] == note.bytes)
  }

  @Test func sameProviderFilenameGetsDistinctPathsAndDraftIsConsumed() throws {
    defer { clean() }
    let first = try enqueue()
    let second = try enqueue()
    #expect(first.path != second.path)
    #expect(try queue.read(first.id).attachmentPath != queue.read(second.id).attachmentPath)
    let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    #expect(!files.contains { $0.hasSuffix(".draft") })
    #expect(files.filter { $0.hasSuffix(".blob") }.count == 2)
  }

  @Test func oldQueuedNoteCanStillUpload() async throws {
    defer { clean() }
    let id = UUID()
    let data = Data("original".utf8)
    let original: [String: Any] = [
      "id": id.uuidString, "created": Date(),
      "repository": ["id": 9, "fullName": "sample/inbox", "branch": "main"] as [String: Any],
      "state": "queued", "bytes": data, "attempts": 0, "uncertain": false,
    ]
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: original, format: .binary, options: 0)
      .write(to: folder.appending(path: id.uuidString + ".plist"))
    let entry = try #require(try queue.entries().first)
    #expect(entry.attachment == nil)
    _ = await deliver(id)
    #expect(await server.content == [entry.path: data])
  }

  @Test func storageFailureKeepsDraftAndDoesNotAcknowledge() throws {
    defer { clean() }
    let file = try stage()
    let note = try InboxNote(capture: Capture(attachment: file), repository: repo)
    try FileManager.default.createDirectory(
      at: queue.payload(note.id), withIntermediateDirectories: true)
    #expect(throws: (any Error).self) { try queue.enqueue(note) }
    #expect(try queue.entries().isEmpty)
    #expect(try Data(contentsOf: file.url) == sample)
  }
}

extension AttachmentTests {
  @Test func cleanupPreservesPendingAndUnreadableRecords() throws {
    defer { clean() }
    let pending = try enqueue()
    let unreadable = try enqueue()
    try Data().write(to: folder.appending(path: unreadable.id.uuidString + ".plist"))
    let orphan = queue.payload(UUID())
    try sample.write(to: orphan)
    let draft = try stage()
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    try queue.cleanAbandonedFiles(now: now) { _ in now }
    #expect(try Data(contentsOf: draft.url) == sample)
    let active = try stage()
    try queue.cleanAbandonedFiles(now: now.addingTimeInterval(2 * 86_400), keeping: active) { _ in
      now
    }
    #expect(try Data(contentsOf: active.url) == sample)
    #expect(!FileManager.default.fileExists(atPath: draft.url.path))
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
    #expect(try Data(contentsOf: queue.payload(pending.id)) == sample)
    #expect(try Data(contentsOf: queue.payload(unreadable.id)) == sample)
  }
}

extension AttachmentTests {
  @Test func deniedVerificationPreservesUncertaintyAndOriginalFile() async throws {
    defer { clean() }
    let note = try enqueue()
    await server.denyVerification()
    #expect(await deliver(note.id) == .failed(.accessDenied))
    let entry = try queue.read(note.id)
    #expect(entry.uncertain)
    #expect(entry.state == .paused)
    #expect(entry.reason == .accessDenied)
    #expect(try Data(contentsOf: queue.payload(note.id)) == sample)
    #expect(await server.writes == [path(note)])
    _ = await deliver(note.id)
    #expect(await server.writes == [path(note), note.path])
    #expect(try queue.read(note.id).state == .saved)
  }

  @Test func directSaveCannotPublishUnverifiedLink() async throws {
    defer { clean() }
    let note = try InboxNote(capture: Capture(attachment: stage()), repository: repo)
    let account = GitHubAccount(repository: repo, token: "fixture")
    let result = await server.client.save(note, using: account)
    #expect(result == .failed(.missingAttachment))
    #expect(await server.writes.isEmpty)
  }
}

extension AttachmentTests {
  /// Enqueue stores no summary, so this also covers records queued by older versions.
  @Test func savedPhotoKeepsItsNameButNotItsNote() async throws {
    defer { clean() }
    let note = try enqueue()
    await server.lose(note.path)
    #expect(await deliver(note.id) == .unconfirmed)
    #expect(await deliver(note.id) == .saved(commit: nil))
    var receipt = try queue.read(note.id)
    #expect(receipt.state == .saved && receipt.bytes == nil && receipt.attachment == nil)
    #expect(receipt.summary?.kind == .photo)
    #expect(receipt.summary?.title == "input.png")
    #expect(receipt.summary?.detail == "Photo")
    // Receipts saved before titles existed stay readable.
    receipt.summary = nil
    try queue.write(receipt)
    #expect(try queue.entry(note.id).summary == nil)
  }

  @Test(arguments: ["CSV", "zip", "md", "", "x)y", "é", "extremelylongsuffix"])
  func regularFileSurvivesRetry(suffix: String) async throws {
    defer { clean() }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: "private" + (suffix.isEmpty ? "" : "." + suffix))
    let bytes = Data("\u{feff}title,value\r\n\"a,b\",12\r\n".utf8)
    try bytes.write(to: url)
    let file = try queue.stage(url, as: .file)
    #expect(file.displayName == url.lastPathComponent)
    let metadata = try JSONEncoder().encode(file.info)
    #expect(!String(decoding: metadata, as: UTF8.self).contains("private"))
    let note = try InboxNote(
      capture: Capture(comment: "Compare", attachment: file), repository: repo)
    try queue.enqueue(note)
    let ext = ["CSV", "zip", "md"].contains(suffix) ? suffix.lowercased() : "bin"
    let relative = "assets/\(note.id.uuidString.lowercased()).\(ext)"
    let asset = "inbox/" + relative
    let body = String(decoding: note.bytes, as: UTF8.self)
    #expect(body.contains("[\(file.displayName)](\(relative))\n\nCompare"))
    #expect(try queue.read(note.id).attachmentPath == asset)
    // Only the note text and the line shown in History may carry the original name.
    var entry = try queue.entry(note.id)
    #expect(entry.summary?.title == file.displayName)
    entry.summary = nil
    let receipt = try JSONEncoder().encode(entry)
    #expect(!String(decoding: receipt, as: UTF8.self).contains("private"))
    await server.lose(asset)
    #expect(await deliver(note.id) == .unconfirmed)
    _ = await deliver(note.id)
    #expect(await server.writes == [asset, note.path])
    #expect(await server.content[asset] == bytes)
    #expect(try queue.read(note.id).state == .saved)
  }

  @Test func regularFileBoundaries() throws {
    defer { clean() }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    #expect(throws: CaptureFailure.invalidAttachment) { try queue.stage(folder, as: .file) }
    let url = folder.appending(path: "bad.png")
    let unknown = Data("invalid".utf8)
    try unknown.write(to: url)
    let opaque = try queue.stage(url, as: .file)
    #expect(opaque.info.kind == .file)
    #expect(opaque.info.matches(unknown))
    #expect(opaque.info.relativePath(UUID()).hasSuffix(".png"))
    #expect(throws: CaptureFailure.invalidAttachment) { try queue.stage(url, as: .pdf) }
    let raw = folder.appending(path: "opaque")
    try Data(count: 10_000_001).write(to: raw)
    #expect(throws: CaptureFailure.attachmentTooLarge) { try queue.stage(raw, as: .file) }
  }

  @Test func legacyAttachmentAndUnsafeDecodedSuffix() throws {
    defer { clean() }
    let note = try enqueue()
    let record = folder.appending(path: note.id.uuidString + ".plist")
    var plist = try #require(
      try PropertyListSerialization.propertyList(from: Data(contentsOf: record), format: nil)
        as? [String: Any])
    var info = try #require(plist["attachment"] as? [String: Any])
    info = info.filter { ["size", "kind", "digest"].contains($0.key) }
    func save() throws {
      plist["attachment"] = info
      try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        .write(to: record)
    }
    try save()
    #expect(try queue.read(note.id).attachmentPath == path(note))
    info["kind"] = "file"
    info["suffix"] = "../../evil"
    try save()
    #expect(
      try queue.read(note.id).attachmentPath
        == "inbox/assets/\(note.id.uuidString.lowercased()).bin")
  }
}

extension AttachmentTests {
  @Test(arguments: [196607, 196608, 196609])
  func encodedFileUsesExactBytesAndCleansUp(size: Int) async throws {
    defer { clean() }
    let bytes = sample + Data(repeating: 255, count: size - sample.count)
    let note = try enqueue(bytes)
    let asset = path(note)
    _ = await deliver(note.id)
    #expect(await server.content[asset] == bytes)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy {
        !$0.hasSuffix(".upload")
      })
  }

  @Test func changedPayloadCannotBeUploaded() async throws {
    defer { clean() }
    let note = try enqueue()
    try Data(count: sample.count).write(to: queue.payload(note.id))
    #expect(await deliver(note.id) == .failed(.missingAttachment))
    #expect(await server.writes.isEmpty)
    #expect(try queue.read(note.id).bytes == note.bytes)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy {
        !$0.hasSuffix(".upload")
      })
  }

  @Test func renewalProtectsActiveTransferOnly() throws {
    defer { clean() }
    let note = try enqueue()
    let now = Date(timeIntervalSince1970: 1_000)
    let owner = try #require(try queue.claim(note.id, now: now))
    try queue.renew(owner, now: now.addingTimeInterval(60))
    #expect(try queue.claim(note.id, now: now.addingTimeInterval(121)) == nil)
    let next = try #require(try queue.claim(note.id, now: now.addingTimeInterval(181)))
    #expect(throws: CancellationError.self) {
      try queue.renew(owner, now: now.addingTimeInterval(182))
    }
    #expect(try queue.read(note.id).owner == next.owner)
  }
}

extension AttachmentTests {
  @Test func optInLargeFileBoundaries() throws {
    defer { clean() }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: "data.csv")
    try Data().write(to: url)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    for count in [10_000_001, 39_999_999, 40_000_000, 40_000_001] {
      try handle.truncate(atOffset: UInt64(count))
      #expect(throws: CaptureFailure.attachmentTooLarge) { try queue.stage(url, as: .file) }
      if count > 40_000_000 {
        #expect(throws: CaptureFailure.attachmentTooLarge) {
          try queue.stage(url, as: .file, allowLarge: true)
        }
      } else {
        let file = try queue.stage(url, as: .file, allowLarge: true)
        #expect(file.info.size == count)
        if count == 40_000_000 {
          let body = try file.info.makeUpload(from: file.url, branch: "main")
          let length = try #require(try body.resourceValues(forKeys: [.fileSizeKey]).fileSize)
          #expect(length > 53_333_336 && length < 53_333_500)
        }
      }
    }
  }

  @Test func queuedLargeFileCanFinishWithDefaultLimit() async throws {
    defer { clean() }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: "data.csv")
    let bytes = Data(count: 10_000_001)
    try bytes.write(to: url)
    let file = try queue.stage(url, as: .file, allowLarge: true)
    let note = try InboxNote(capture: Capture(attachment: file), repository: repo)
    try queue.enqueue(note)
    let asset = try #require(try queue.read(note.id).attachmentPath)
    await server.lose(asset)
    #expect(await deliver(note.id) == .unconfirmed)
    #expect(throws: CaptureFailure.attachmentTooLarge) { try queue.stage(url, as: .file) }
    _ = await deliver(note.id)
    #expect(await server.writes == [asset, note.path])
    #expect(await server.content[asset] == bytes)
    #expect(try queue.read(note.id).state == .saved)
  }

  @Test func streamingComparisonAndEscapedBranch() async throws {
    defer { clean() }
    let bytes = sample + Data(count: 70_000)
    let file = try stage(bytes)
    let body = try file.info.makeUpload(from: file.url, branch: "one/\"two")
    let fields = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: body))
    #expect(fields["branch"] == "one/\"two")
    #expect(fields["sha"] == nil)
    #expect(fields["content"] == bytes.base64EncodedString())
    func stream(_ data: Data) -> AsyncStream<UInt8> {
      AsyncStream { sender in
        for byte in data { sender.yield(byte) }
        sender.finish()
      }
    }
    #expect(try await file.info.matchesStream(stream(bytes)))
    #expect(try await !file.info.matchesStream(stream(bytes + Data([0]))))
    #expect(try await !file.info.matchesStream(stream(Data(count: bytes.count))))
    #expect(try await !file.info.matchesStream(stream(bytes.dropLast())))
  }
}

extension AttachmentTests {
  @Test func cancelledShortStreamIsNotAConflict() async throws {
    defer { clean() }
    let info = try stage().info
    let task = Task {
      let (stream, continuation) = AsyncStream<UInt8>.makeStream()
      continuation.yield(0)
      continuation.finish()
      withUnsafeCurrentTask { $0?.cancel() }
      return try await info.matchesStream(stream)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
  }

  @Test func cancellationAfterAssetWriteCanResume() async throws {
    defer { clean() }
    let note = try enqueue()
    let client = GitHubClient { [server] request in
      let result = try await server.respond(request)
      if request.httpMethod == "PUT" {
        withUnsafeCurrentTask { $0?.cancel() }
        try Task.checkCancellation()
      }
      return result
    }
    let outcome = await queue.deliver(note.id, client: client) {
      GitHubAccount(repository: repo, token: "fixture")
    }
    #expect(outcome == .unconfirmed)
    #expect(await server.writes == [path(note)])
    #expect(try Data(contentsOf: queue.payload(note.id)) == sample)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy {
        !$0.hasSuffix(".upload")
      })
    _ = await deliver(note.id)
    #expect(await server.writes == [path(note), note.path])
    #expect(try queue.read(note.id).state == .saved)
  }

  @Test func interruptedVerificationKeepsPayload() async throws {
    defer { clean() }
    let file = try stage()
    let stream = AsyncThrowingStream<UInt8, Error> { continuation in
      continuation.yield(0)
      continuation.finish(throwing: URLError(.networkConnectionLost))
    }
    await #expect(throws: URLError.self) { try await file.info.matchesStream(stream) }
    #expect(try Data(contentsOf: file.url) == sample)
  }
}

extension AttachmentTests {
  @Test(arguments: [1, 2, 3, 4, 5, 6])
  func disconnectBetweenAssetAndNoteRequests(after: Int) async throws {
    defer { clean() }
    let note = try enqueue()
    actor Requests {
      var count = 0
      func sent() { count += 1 }
    }
    let requests = Requests()
    let client = GitHubClient { [server] request in
      await requests.sent()
      return try await server.respond(request)
    }
    _ = await queue.deliver(note.id, client: client) {
      await requests.count < after ? GitHubAccount(repository: repo, token: "fixture") : nil
    }
    let entry = try queue.read(note.id)
    #expect(await requests.count == after)
    #expect(entry.state == .paused)
    #expect(entry.reason == .unconfigured)
    #expect(entry.uncertain == (after == 4))
    #expect(entry.bytes == note.bytes)
    #expect(try Data(contentsOf: queue.payload(note.id)) == sample)
    #expect(await server.writes == (after >= 4 ? [path(note)] : []))
  }
}

extension AttachmentTests {
  @Test(arguments: [false, true], [false, true])
  func explicitConflictRepairComparesBothPathsBeforeCreatingMissingFiles(
    missingAsset: Bool, missingNote: Bool
  ) async throws {
    defer { clean() }
    let note = try enqueue()
    let asset = path(note)
    let other = Data("different".utf8)
    await server.replace(asset, with: other)
    #expect(await deliver(note.id) == .conflict)
    let relaunched = CaptureQueue(directory: folder)
    let account = GitHubAccount(repository: repo, token: "fixture")
    #expect(await relaunched.deliver(note.id, client: server.client) { account } == .conflict)
    await server.replace(asset, with: nil)
    await server.replace(note.path, with: other)
    #expect(await relaunched.deliver(note.id, client: server.client) { account } == .conflict)
    let unavailable = GitHubClient { [server] request in
      if request.url?.path.hasSuffix(note.path) == true && request.httpMethod == "GET" {
        return .init(status: 503, data: Data())
      }
      return try await server.respond(request)
    }
    #expect(await relaunched.deliver(note.id, client: unavailable) { account } == .conflict)
    #expect(try queue.read(note.id).reason == .unavailable)
    #expect(await server.writes.isEmpty)
    #expect(try Data(contentsOf: queue.payload(note.id)) == sample)
    #expect(try queue.read(note.id).bytes == note.bytes)
    await server.replace(asset, with: missingAsset ? nil : sample)
    await server.replace(note.path, with: missingNote ? nil : note.bytes)
    let result = await relaunched.deliver(note.id, client: server.client) { account }
    guard case .saved = result else {
      Issue.record("The repaired capture should have become a receipt")
      return
    }
    let expected = (missingAsset ? [asset] : []) + (missingNote ? [note.path] : [])
    #expect(await server.writes == expected)
    #expect(try queue.read(note.id).state == .saved)
    #expect(try queue.read(note.id).bytes == nil)
    #expect(!FileManager.default.fileExists(atPath: queue.payload(note.id).path))
  }
}

extension AttachmentTests {
  @Test func reviewingAndSplittingKeepsEveryFileAndOnlyReviewedText() throws {
    defer { clean() }
    let files = try [stage(), stage()]
    let draft = Capture(
      text: "Body", comment: "https://example.org/a?token=private", attachments: files)
    let clean = try #require(try draft.cleaningSensitiveLinks())
    #expect(clean.attachments.elementsEqual(files, by: { $0 === $1 }))
    #expect(throws: CaptureFailure.multipleAttachments) {
      try InboxNote(capture: clean, repository: repo)
    }
    let tooMany = Capture(attachments: Array(repeating: files[0], count: Capture.maximumFiles + 1))
    #expect(throws: CaptureFailure.multipleAttachments) { try tooMany.notes(for: repo) }
    let notes = try clean.notes(for: repo)
    #expect(notes.count == 2)
    #expect(Set(notes.map(\.id)).count == 2)
    for (note, file) in zip(notes, files) {
      #expect(note.attachment === file)
      let markdown = String(decoding: note.bytes, as: UTF8.self)
      #expect(markdown.contains(file.info.relativePath(note.id)))
      #expect(markdown.contains("Body\n\n<https://example.org/a>"))
      #expect(!markdown.contains("private"))
    }
    try queue.cleanAbandonedFiles(keeping: files) { _ in .distantPast }
    for file in files { #expect(try Data(contentsOf: file.url) == sample) }
  }
}
