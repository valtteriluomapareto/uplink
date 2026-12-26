import UniformTypeIdentifiers
@testable import KnowledgeHubCore
import Foundation
import Testing
@testable import KnowledgeHub

@MainActor
struct CaptureInputTests {
  @Test func urlTakesPriorityOverTitle() async throws {
    let source = try #require(URL(string: "https://example.org/bike"))
    let input = try await ShareInput.capture(
      [NSItemProvider(object: "Title" as NSString), NSItemProvider(object: source as NSURL)])
    #expect(input.sourceURL == source)
    #expect(input.text == source.absoluteString)
    #expect(input.sharedText == "Title")
  }

  @Test func linkKeepsHostTextUnlessItRepeatsTheURL() async throws {
    let source = try #require(URL(string: "https://example.org/bike"))
    let link = NSItemProvider(object: source as NSURL)
    #expect(try await ShareInput.capture([link]).sharedText.isEmpty)
    #expect(try await ShareInput.capture([link], fallback: "Page title").sharedText == "Page title")
    let repeated = NSItemProvider(object: " \(source.absoluteString)\n" as NSString)
    #expect(try await ShareInput.capture([link, repeated]).sharedText.isEmpty)
    #expect(
      try await ShareInput.capture([repeated, link], fallback: "Page title").sharedText
        == "Page title")
    let selected = NSItemProvider(object: "Selected" as NSString)
    #expect(
      try await ShareInput.capture([link, selected], fallback: "Page title").sharedText
        == "Selected")
  }

  @Test func linkNeverReadsADocumentOrLocalPath() async throws {
    let source = try #require(URL(string: "https://example.org/bike"))
    let link = NSItemProvider(object: source as NSURL)
    let document = NSItemProvider(object: "Private contents" as NSString)
    document.suggestedName = "Notes.txt"
    let input = try await ShareInput.capture([link, document], fallback: "file:///tmp/Notes.txt")
    #expect(input.sourceURL == source)
    #expect(input.sharedText.isEmpty)
    let broken = NSItemProvider()
    broken.registerItem(forTypeIdentifier: UTType.plainText.identifier) { done, _, _ in
      done?(nil, CocoaError(.fileReadCorruptFile))
    }
    #expect(try await ShareInput.capture([link, broken]).sharedText.isEmpty)
  }

  @Test func webLinkTakesPriorityOverPreviewImage() async throws {
    let source = try #require(URL(string: "https://example.org/article"))
    let link = NSItemProvider(object: source as NSURL)
    let preview = NSItemProvider(item: Data() as NSData, typeIdentifier: "public.png")
    let separate = try await ShareInput.capture([link, preview])
    #expect(separate.sourceURL == source)
    link.registerItem(forTypeIdentifier: "public.png") { done, _, _ in
      done?(nil, CocoaError(.fileReadCorruptFile))
    }
    let combined = try await ShareInput.capture([link])
    #expect(combined.sourceURL == source)
    #expect(combined.attachment == nil)
  }

  @Test func plainTextFallback() async {
    let bad = NSItemProvider()
    bad.registerItem(forTypeIdentifier: "public.url") { callback, _, _ in
      callback?(nil, CocoaError(.fileReadCorruptFile))
    }
    let input = try? await ShareInput.capture([bad, NSItemProvider(object: "Text" as NSString)])
    #expect(input?.text == "Text")
    #expect(input?.sourceURL == nil)
    #expect((try? await ShareInput.capture([])) == nil)
    #expect(
      (try? await ShareInput.capture([
        NSItemProvider(object: URL(fileURLWithPath: "/tmp/file") as NSURL)
      ]))
        == nil)
  }
}

extension CaptureInputTests {
  @Test func validTextCanStartWithFileLabel() async {
    let input = try? await ShareInput.capture([], fallback: "File: quarterly report")
    #expect(input?.text == "File: quarterly report")
  }
}

extension CaptureInputTests {
  @Test func mixedItemsOrEmptyImagesDoNotBecomeText() async {
    let image = NSItemProvider(item: Data("other".utf8) as NSData, typeIdentifier: "public.png")
    await #expect(throws: CaptureFailure.multipleAttachments) {
      try await ShareInput.capture(
        [image, NSItemProvider(object: "Text" as NSString)], fallback: "title")
    }
    let unsupported = NSItemProvider(item: Data() as NSData, typeIdentifier: "com.compuserve.gif")
    await #expect(throws: CaptureFailure.invalidAttachment) {
      try await ShareInput.capture([unsupported], fallback: "title")
    }
  }

  @Test(arguments: [UTType.png, UTType.jpeg])
  func pngSurvivesProviderAndCanSaveWithoutBody(declared: UTType) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: folder)
    let url = folder.appending(path: "image." + (declared == .jpeg ? "jpg" : "png"))
    let bytes = try #require(
      Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
      ))
    try bytes.write(to: url)
    let picker = try await AttachmentPicker.stage(url, queue: queue)
    #expect(picker.info.kind == .png)
    #expect(try Data(contentsOf: picker.url) == bytes)
    let input = NSItemProvider()
    input.registerFileRepresentation(
      forTypeIdentifier: declared.identifier, fileOptions: [], visibility: .all
    ) { done in
      done(url, false, nil)
      return nil
    }
    let draft = try await ShareInput.capture([input], queue: queue)
    try? FileManager.default.removeItem(at: url)
    #expect(draft.text.isEmpty)
    #expect(draft.attachment?.info.kind == .png)
    let store = AccountKeychain(service: "test-\(UUID())")
    let repo = Repository(id: 1, fullName: "example/notes", branch: "main")
    try await store.store(GitHubAccount(repository: repo, token: "fixture"))
    let service = InboxService(
      keychain: store, client: GitHubClient { _ in throw CaptureFailure.offline }, queue: queue)
    let editor = CaptureEditor(draft: draft, service: service)
    await editor.refresh()
    #expect(editor.canSave)
    await editor.save()
    #expect(editor.session.state == .finished(.queued))
    editor.startOver()
    #expect(editor.uploads.title == "1 capture waiting")
    let entry = try #require(try queue.entries().first)
    #expect(entry.attachmentPath?.hasSuffix(".png") == true)
    #expect(try Data(contentsOf: queue.payload(entry.id)) == bytes)
    try await store.remove()
  }
}

extension CaptureInputTests {
  @Test func binaryFilesCannotFallBackToTitle() async {
    let binary = NSItemProvider(item: Data() as NSData, typeIdentifier: "public.data")
    await #expect(throws: CaptureFailure.invalidAttachment) {
      try await ShareInput.capture([binary], fallback: "title")
    }
  }

  @Test func largeFileQueuesBeforeTryingAndPausesWithoutCredentials() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: folder)
    let url = folder.appending(path: "image.png")
    let pixel = try #require(
      Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
      ))
    let bytes = pixel + Data(count: 1_000_001 - pixel.count)
    try bytes.write(to: url)
    let repo = Repository(id: 1, fullName: "example/notes", branch: "main")
    let draft = Capture(attachment: try queue.stage(url, as: .png))
    let note = try InboxNote(capture: draft, repository: repo)
    let service = InboxService(
      keychain: AccountKeychain(service: "test-\(UUID())"),
      client: GitHubClient { _ in
        Issue.record("Unexpected extension upload")
        throw CaptureFailure.offline
      }, queue: queue, fromExtension: true)
    #expect(await service.submit(note, recheck: false) == .queued)
    #expect(await service.submit(note, recheck: true) == .failed(.unconfigured))
    let entries = try await service.entries()
    #expect(entries.map(\.id) == [note.id])
    #expect(entries.first?.state == .paused)
    #expect(entries.first?.sharedFile == true)
    #expect(try Data(contentsOf: queue.payload(note.id)) == bytes)
    let app = InboxService(
      keychain: AccountKeychain(service: "test-\(UUID())"),
      client: GitHubClient { _ in
        Issue.record("Missing account should prevent all requests")
        throw CaptureFailure.unconfigured
      }, queue: CaptureQueue(directory: folder))
    let reopened = CaptureEditor(service: app)
    await reopened.resumeUploads(onActivation: true)
    #expect(reopened.uploads.title == "1 capture needs attention")
    #expect(try queue.entry(note.id).state == .paused)
  }
}

extension CaptureInputTests {
  @Test(arguments: [true, false])
  func csvWinsOverText(textFirst: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let url = dir.appending(path: "private.CSV")
    let bytes = Data("\u{feff}title,value\r\n\"a,b\",12\r\n".utf8)
    try bytes.write(to: url)
    let provider = NSItemProvider()
    provider.suggestedName = "Timetable.csv"
    func registerText() {
      provider.registerDataRepresentation(
        forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all
      ) { done in
        done(Data("title".utf8), nil)
        return nil
      }
    }
    if textFirst { registerText() }
    provider.registerFileRepresentation(
      forTypeIdentifier: UTType.commaSeparatedText.identifier, fileOptions: [], visibility: .all
    ) { done in
      done(url, false, nil)
      return nil
    }
    if !textFirst { registerText() }
    let fromShare = try await ShareInput.capture([provider], queue: queue)
    let fromPicker = try await AttachmentPicker.stage(url, queue: queue)
    try FileManager.default.removeItem(at: url)
    for file in [try #require(fromShare.attachment), fromPicker] {
      #expect(try Data(contentsOf: file.url) == bytes)
      #expect(file.info.label == "CSV")
    }
    #expect(fromShare.attachment?.displayName == "Timetable.csv")
    #expect(fromPicker.displayName == "private.CSV")
    #expect(fromShare.text.isEmpty)
  }

  @Test func fileURLAloneDoesNotGrantAccess() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appending(path: "sample.zip")
    let bytes = Data([80, 75, 5, 6]) + Data(count: 18)
    try bytes.write(to: url)
    await #expect(throws: CaptureFailure.invalidAttachment) {
      try await ShareInput.capture(
        [NSItemProvider(object: url as NSURL)], fallback: "title",
        queue: CaptureQueue(directory: dir))
    }
    let file = try await AttachmentPicker.stage(url, queue: CaptureQueue(directory: dir))
    #expect(try Data(contentsOf: file.url) == bytes)
    #expect(file.info.label == "ZIP")
  }
}

extension CaptureInputTests {
  @Test(arguments: [true, false])
  func explicitDataBeatsTitle(textFirst: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appending(path: "report.bin")
    let bytes = Data([0, 1, 255])
    try bytes.write(to: url)
    let provider = NSItemProvider()
    provider.suggestedName = "report.bin"
    func title() {
      provider.registerDataRepresentation(
        forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all
      ) { done in
        done(Data("Title".utf8), nil)
        return nil
      }
    }
    if textFirst { title() }
    provider.registerFileRepresentation(
      forTypeIdentifier: UTType.data.identifier, fileOptions: [], visibility: .all
    ) { done in
      done(url, false, nil)
      return nil
    }
    if !textFirst { title() }
    let draft = try await ShareInput.capture([provider], queue: CaptureQueue(directory: dir))
    let file = try #require(draft.attachment)
    #expect(try Data(contentsOf: file.url) == bytes)
  }
  @Test func folderCannotBecomeTitle() async throws {
    let folder = NSItemProvider(item: Data() as NSData, typeIdentifier: UTType.folder.identifier)
    await #expect(throws: CaptureFailure.invalidAttachment) {
      try await ShareInput.capture([folder], fallback: "title")
    }
    let text = NSItemProvider(object: "Selected" as NSString)
    text.suggestedName = "Chapter 2. Intro"
    #expect(try await ShareInput.capture([text]).text == "Selected")
  }
}

extension CaptureInputTests {
  @Test func largeFilesRequireAppOptIn() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let url = dir.appending(path: "large.png")
    let png = try #require(
      Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
      ))
    try png.write(to: url)
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: 10_000_001)
    try handle.close()
    await #expect(throws: CaptureFailure.attachmentTooLarge) {
      try await AttachmentPicker.stage(url, queue: queue)
    }
    let attachment = try await AttachmentPicker.stage(url, queue: queue, allowLarge: true)
    #expect(attachment.info.size == 10_000_001)
    let provider = NSItemProvider()
    provider.registerFileRepresentation(
      forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .all
    ) { done in
      done(url, false, nil)
      return nil
    }
    await #expect(throws: CaptureFailure.attachmentTooLarge) {
      try await ShareInput.capture([provider], queue: queue)
    }
    let photo = try await ShareInput.capture([provider], queue: queue, allowLarge: true)
    #expect(photo.attachment?.info.size == 10_000_001)
  }
}

extension CaptureInputTests {
  @Test func rejectedWebURLCannotBecomeTitleOrPreview() async throws {
    let url = try #require(URL(string: "https://person@example.org/page"))
    let provider = NSItemProvider(object: url as NSURL)
    provider.registerDataRepresentation(
      forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all
    ) { done in
      done(Data("Title".utf8), nil)
      return nil
    }
    let image = NSItemProvider(item: Data() as NSData, typeIdentifier: "public.png")
    for providers in [
      [provider], [provider, image], [NSItemProvider(object: url.absoluteString as NSString)], [],
    ] {
      await #expect(throws: CaptureFailure.linkCredentials) {
        try await ShareInput.capture(providers, fallback: url.absoluteString, queue: nil)
      }
    }
  }
}

extension CaptureInputTests {
  @Test func multipleSharedFilesAreQueuedInOrderBeforeDelivery() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queue = CaptureQueue(directory: dir)
    let names = ["first.csv", "second.csv"]
    let providers = try names.map { name in
      let url = dir.appending(path: name)
      try Data(name.utf8).write(to: url)
      let provider = NSItemProvider()
      provider.suggestedName = name
      provider.registerFileRepresentation(
        forTypeIdentifier: UTType.commaSeparatedText.identifier, fileOptions: [], visibility: .all
      ) { done in
        done(url, false, nil)
        return nil
      }
      return provider
    }
    let service = InboxService(
      client: GitHubClient { _ in
        Issue.record("Enqueue should not send any requests")
        throw CaptureFailure.offline
      }, queue: queue, fromExtension: true)
    var checks = 0
    await #expect(throws: CaptureFailure.multipleAttachments) {
      try await ShareInput.capture(
        Array(repeating: providers[0], count: Capture.maximumFiles + 1), queue: queue
      ) { checks += 1 }
    }
    #expect(checks == 0)
    let draft = try await ShareInput.capture(providers, queue: queue) { checks += 1 }
    #expect(checks == 1)
    #expect(draft.attachments.map(\.displayName) == names)
    let repo = Repository(id: 1, fullName: "example/notes", branch: "main")
    let result = await service.enqueueFiles(draft, to: repo)
    #expect(result.error == nil)
    #expect(result.ids.count == 2)
    for (id, name) in zip(result.ids, names) {
      #expect(try queue.entry(id).state == .queued)
      #expect(try Data(contentsOf: queue.payload(id)) == Data(name.utf8))
    }
    let bad = NSItemProvider(item: Data() as NSData, typeIdentifier: "public.png")
    await #expect(throws: CaptureFailure.invalidAttachment) {
      try await ShareInput.capture([providers[0], bad], fallback: "title", queue: queue)
    }
    #expect(try queue.entries().count == 2)
  }
}
