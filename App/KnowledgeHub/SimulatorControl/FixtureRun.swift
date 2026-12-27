#if DEBUG && targetEnvironment(simulator)
  import KnowledgeHubCore
  import UIKit

  enum Fixture: String, CaseIterable {
    case newCapture = "new-capture"
    case saved
    case attachmentLarge = "attachment-large"
    case saveUnconfirmed = "save-unconfirmed"
    case historyMixed = "history-mixed"
    case repositoryPicker = "repository-picker"
  }

  enum ControlLaunch: Equatable {
    case normal, invalid
    case fixture(Fixture, UUID, Bool)

    static func parse(_ args: [String]) -> Self {
      guard args.contains(where: { $0.hasPrefix("--hub") }) else { return .normal }
      var name: Fixture?
      var run: UUID?
      var shot = false
      var remaining = args.makeIterator()
      while let key = remaining.next() {
        switch key {
        case "--hub-run" where run == nil:
          guard let value = remaining.next(), let id = UUID(uuidString: value) else {
            return .invalid
          }
          run = id
        case "--hub-fixture" where name == nil:
          guard let value = remaining.next(), let fixture = Fixture(rawValue: value) else {
            return .invalid
          }
          name = fixture
        case "--hub-shot" where !shot: shot = true
        default: if key.hasPrefix("--hub") { return .invalid }
        }
      }
      guard let name, let run else { return .invalid }
      return .fixture(name, run, shot)
    }
  }

  private actor MemoryAccount: AccountStore {
    private var account: GitHubAccount?
    func read() -> GitHubAccount? { account }
    func store(_ account: GitHubAccount, ifCurrent: @Sendable () throws -> Void = {}) throws {
      try ifCurrent()
      self.account = account
    }
    func remove() { account = nil }
  }

  actor FixtureTransport {
    private(set) var calls = 0
    private let fixture: Fixture
    init(_ fixture: Fixture) { self.fixture = fixture }

    func respond(_ request: URLRequest) throws -> (Int, Data) {
      calls += 1
      let record =
        #"{"id":1,"private":true,"visibility":"private","full_name":"alex/fieldnotes","default_branch":"main"}"#
      let second =
        #"{"id":2,"private":true,"visibility":"private","full_name":"alex/reading-list","default_branch":"main"}"#
      let path = request.url?.path ?? ""
      let method = request.httpMethod
      if fixture == .repositoryPicker, method == "GET", path == "/user/repos" {
        return (200, Data("[\(record),\(second)]".utf8))
      }
      guard [.historyMixed, .saveUnconfirmed, .saved].contains(fixture) else {
        throw CaptureFailure.rejected
      }
      if method == "GET", path == "/repos/alex/fieldnotes" { return (200, Data(record.utf8)) }
      let prefix = "/repos/alex/fieldnotes/contents/"
      guard path.hasPrefix(prefix + "inbox/"), path.hasSuffix(".md") else {
        throw CaptureFailure.rejected
      }
      if method == "PUT" {
        if fixture == .saved || (fixture == .historyMixed && path.hasSuffix("000000000003.md")) {
          let receipt = [
            "content": ["path": String(path.dropFirst(prefix.count))],
            "commit": ["sha": String(repeating: "a", count: 40)],
          ]
          return (201, try JSONEncoder().encode(receipt))
        }
        throw URLError(.networkConnectionLost)
      }
      guard method == "GET" else { throw CaptureFailure.rejected }
      return (503, Data())
    }
  }

  @MainActor
  struct FixtureRun {
    let fixture: Fixture
    let editor: CaptureEditor
    let history: CaptureHistory
    let setup: RepositorySetup
    let transport: FixtureTransport

    static func seed(_ fixture: Fixture, in directory: URL) async throws -> Self {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let queue = CaptureQueue(directory: directory)
      let store = MemoryAccount()
      let repo = Repository(id: 1, fullName: "alex/fieldnotes", branch: "main")
      let transport = FixtureTransport(fixture)
      let service = InboxService(
        keychain: store,
        client: .simulated { request in
          try await transport.respond(request)
        }, queue: queue, fromExtension: fixture == .attachmentLarge || fixture == .saveUnconfirmed)
      let setup = RepositorySetup(repository: nil, service: service)
      let history = CaptureHistory(service: service)
      if fixture != .repositoryPicker {
        try await store.store(GitHubAccount(repository: repo, token: "synthetic"))
      }

      var draft = Capture()
      if fixture == .attachmentLarge {
        let pdf = directory.appending(path: "route.pdf")
        defer { try? FileManager.default.removeItem(at: pdf) }
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 600)
        var data = UIGraphicsPDFRenderer(bounds: bounds).pdfData { context in
          context.beginPage()
          ("Weekend route" as NSString).draw(at: CGPoint(x: 24, y: 24), withAttributes: nil)
        }
        // Keep the PDF trailer and offsets valid by padding before the cross-reference pointer.
        guard data.count < 2_400_000,
          let marker = data.range(of: Data("startxref".utf8), options: .backwards)
        else {
          throw CaptureFailure.invalidAttachment
        }
        data.insert(
          contentsOf: Data(repeating: 32, count: 2_400_000 - data.count), at: marker.lowerBound)
        try data.write(to: pdf)
        let file = try queue.stage(pdf, as: .pdf)
        guard file.info.requiresApp else { throw CaptureFailure.invalidAttachment }
        draft = Capture(comment: "Check the ferry times before Saturday’s ride.", attachment: file)
      } else if fixture == .newCapture || fixture == .saved {
        draft = Capture(
          text: "Take the ferry to the island, then follow the coast road to the lighthouse.",
          comment: "Saturday’s ride. Pack lunch and check the last ferry home.")
      } else if fixture == .saveUnconfirmed {
        draft = Capture(text: "Compare the gearing and tyre clearance with my current bike.")
      }

      let editor = CaptureEditor(draft: draft, service: service)
      await editor.refresh()
      switch fixture {
      case .saved:
        await editor.save()
        let items = try await service.entries()
        guard case .finished(.saved) = editor.session.state, items.map(\.state) == [.saved],
          items.first?.id == editor.session.note?.id
        else { throw CaptureFailure.rejected }
      case .newCapture, .attachmentLarge:
        guard editor.canSave else { throw CaptureFailure.invalidCapture }
      case .saveUnconfirmed:
        await editor.save()
        let items = try await service.entries()
        guard editor.session.state == .finished(.unconfirmed), items.map(\.state) == [.unconfirmed],
          items.first?.id == editor.session.note?.id, await transport.calls == 3
        else { throw CaptureFailure.rejected }
      case .historyMixed:
        let list = directory.appending(path: "Packing list.txt")
        defer { try? FileManager.default.removeItem(at: list) }
        try Data("Pump, spare tube, lights".utf8).write(to: list)
        // The transport accepts notes only, so the file belongs to the capture that stays queued.
        let captures = [
          Capture(attachment: try queue.stage(list, as: .file)),
          Capture(text: "Compare the gearing and tyre clearance with my current bike."),
          Capture(
            text: "https://example.com/coast-road", sharedText: "Coast road cycling guide",
            sourceURL: URL(string: "https://example.com/coast-road")),
        ]
        for (index, capture) in zip(1..., captures) {
          guard let id = UUID(uuidString: "00000000-0000-4000-8000-00000000000\(index)") else {
            throw CaptureFailure.invalidCapture
          }
          try queue.enqueue(
            InboxNote(
              capture: capture, repository: repo, id: id,
              created: Date(timeIntervalSince1970: 1_780_000_000 - Double(index * 3600))))
          if index > 1 { _ = await service.deliver(id) }
        }
        await history.reload(editor.session)
        guard history.items.map(\.state) == [.queued, .unconfirmed, .saved] else {
          throw CaptureFailure.storage
        }
      case .repositoryPicker:
        setup.token = "synthetic"
        await setup.discover()
        guard setup.page == .picker, setup.choices?.repositories.count == 2, setup.selection == nil,
          await store.read() == nil
        else { throw CaptureFailure.invalidSettings }
      }
      return Self(
        fixture: fixture, editor: editor, history: history, setup: setup, transport: transport)
    }
  }
#endif
