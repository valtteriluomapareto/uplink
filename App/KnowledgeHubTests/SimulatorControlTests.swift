#if DEBUG && targetEnvironment(simulator)
  import Foundation
  import SwiftUI
  @testable import KnowledgeHubCore
  import Testing
  @testable import KnowledgeHub

  @MainActor
  struct SimulatorControlTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    @Test func strictLaunchSelection() throws {
      let run = UUID()
      let flags = ["--hub-fixture", "history-mixed", "--hub-run", run.uuidString]
      #expect(ControlLaunch.parse(["-AppleLanguages", "(en)"]) == .normal)
      #expect(ControlLaunch.parse(flags) == .fixture(.historyMixed, run, false))
      #expect(ControlLaunch.parse(flags + ["--hub-shot"]) == .fixture(.historyMixed, run, true))
      for bad in [
        ["--hub-run"], ["--hub-unknown"], ["--hub-shot"], flags + flags,
        flags + ["--hub-shot", "--hub-shot"], flags + ["--hub-foo"], ["--hub-fixture", "missing"],
        ["--hub-run", "bad", "--hub-fixture", "history-mixed"],
      ] {
        #expect(ControlLaunch.parse(bad) == .invalid)
      }
    }

    @Test func populatedCaptureAndConfirmedReceipt() async throws {
      defer { try? FileManager.default.removeItem(at: root) }
      let draft = try await FixtureRun.seed(.newCapture, in: root.appending(path: "draft"))
      #expect(draft.editor.canSave)
      #expect(!draft.editor.draft.text.isEmpty && !draft.editor.draft.comment.isEmpty)
      #expect(try draft.snapshot(id: UUID()).screen == "capture")
      #expect(await draft.transport.calls == 0)

      let saved = try await FixtureRun.seed(.saved, in: root.appending(path: "saved"))
      let entries = try await saved.editor.service.entries()
      #expect(entries.map(\.state) == [.saved])
      #expect(entries.first?.id == saved.editor.session.note?.id)
      #expect(saved.editor.draft.markdown == draft.editor.draft.markdown)
      #expect(await saved.transport.calls == 2)
      let snapshot = try saved.snapshot(id: UUID())
      #expect(snapshot.screen == "receipt" && snapshot.outcome == "saved")
      #expect(snapshot.counts == ["saved": 1])
    }

    @Test func largeSharedAttachmentSurvivesOfflineAttempt() async throws {
      defer { try? FileManager.default.removeItem(at: root) }
      let run = try await FixtureRun.seed(.attachmentLarge, in: root)
      #expect(run.editor.canSave)
      let file = try #require(run.editor.draft.attachment)
      #expect(file.info.requiresApp && file.info.size <= AttachmentInfo.limit)
      let bytes = try Data(contentsOf: file.url)
      await run.editor.save()
      #expect(run.editor.session.state == .finished(.queued))
      let reopened = CaptureQueue(directory: root)
      let items = try reopened.entries()
      #expect(items.map(\.state) == [.queued])
      let item = try #require(items.first)
      #expect(try Data(contentsOf: reopened.payload(item.id)) == bytes)
      #expect(item.reason == .offline)
      #expect(await run.transport.calls == 1)
    }

    @Test func lostWriteAndUncertainReadMatchDisplayedSession() async throws {
      defer { try? FileManager.default.removeItem(at: root) }
      let run = try await FixtureRun.seed(.saveUnconfirmed, in: root)
      let items = try await run.editor.service.entries()
      #expect(items.map(\.state) == [.unconfirmed])
      #expect(items.first?.id == run.editor.session.note?.id)
      #expect(run.editor.session.state == .finished(.unconfirmed))
      #expect(await run.transport.calls == 3)
    }

    @Test func mixedHistorySurvivesReload() async throws {
      defer { try? FileManager.default.removeItem(at: root) }
      let run = try await FixtureRun.seed(.historyMixed, in: root)
      let ids = run.history.items.map(\.id)
      #expect(run.history.items.map(\.state) == [.queued, .unconfirmed, .saved])
      await run.history.reload(run.editor.session)
      #expect(run.history.items.map(\.id) == ids)
      let reopened = CaptureHistory(service: run.editor.service)
      await reopened.reload(run.editor.session)
      #expect(reopened.items.map(\.id) == ids)
      #expect(reopened.items.map(\.state) == [.queued, .unconfirmed, .saved])
      #expect(reopened.items.map(\.summary?.kind) == [.file, .text, .link])
      #expect(reopened.items.last?.summary?.title == "Coast road cycling guide")
    }

    @Test func pickerRequiresSelectionAndNeverStoresAnAccount() async throws {
      defer { try? FileManager.default.removeItem(at: root) }
      let run = try await FixtureRun.seed(.repositoryPicker, in: root)
      #expect(run.setup.page == .picker)
      #expect(run.setup.choices?.repositories.count == 2)
      #expect(run.setup.selection == nil)
      #expect(try await run.editor.service.destination() == nil)
      #expect(await run.transport.calls == 1)
    }

    @Test func initialSnapshotsOnlyExposeSafeFields() async throws {
      defer { try? FileManager.default.removeItem(at: root) }
      for fixture in Fixture.allCases {
        let run = try await FixtureRun.seed(fixture, in: root.appending(path: fixture.rawValue))
        let id = UUID()
        let bytes = try JSONEncoder().encode(run.snapshot(id: id))
        let json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var keys: Set<String> = ["schema", "fixture", "run", "screen", "ready"]
        if fixture == .repositoryPicker {
          keys.formUnion(["pickerCount", "hasSelection"])
        } else {
          keys.insert("counts")
          if fixture == .saveUnconfirmed || fixture == .saved { keys.insert("outcome") }
        }
        #expect(Set(json.keys) == keys)
        #expect(json["run"] as? String == id.uuidString)
        let encoded = String(decoding: bytes, as: UTF8.self)
        for value in ["synthetic", "alex", "inbox", "http", "ferry", "gearing", ".pdf", ".md"]
          + run.history.items.map({ $0.id.uuidString.lowercased() })
        {
          #expect(!encoded.contains(value))
        }
      }
    }

    @Test func onlyNormalLaunchBuildsTheLiveApp() {
      var builds = 0
      func live() -> EmptyView {
        builds += 1
        return EmptyView()
      }
      for fixture in Fixture.allCases {
        _ = ControlLaunch.fixture(fixture, UUID(), true).root(normal: live)
      }
      _ = ControlLaunch.invalid.root(normal: live)
      #expect(builds == 0)
      _ = ControlLaunch.normal.root(normal: live)
      #expect(builds == 1)
    }

    @Test func reactivationCannotExportEditedContent() async throws {
      defer { try? FileManager.default.removeItem(at: root) }
      let run = try await FixtureRun.seed(.attachmentLarge, in: root)
      let export = InitialExport()
      var writes = 0
      export.once { writes += 1 }
      #expect(writes == 1)
      run.editor.draft.comment = "Edited after screenshot"
      export.invalidate()
      export.once { writes += 1 }
      #expect(writes == 1)
      let interrupted = InitialExport()
      interrupted.invalidate()
      interrupted.once { writes += 1 }
      #expect(writes == 1)
    }

    @Test func seedingFailureAndNormalResume() async throws {
      defer { try? FileManager.default.removeItem(at: root) }
      let store = AccountKeychain(service: "test-\(UUID())")
      let repo = Repository(id: 99, fullName: "example/sentinel", branch: "main")
      try await store.store(GitHubAccount(repository: repo, token: "sentinel"))
      let queue = CaptureQueue(directory: root.appending(path: "normal"))
      let note = try InboxNote(capture: Capture(text: "Sentinel"), repository: repo)
      try queue.enqueue(note)
      let bad = root.appending(path: "blocked")
      try Data().write(to: bad)
      await #expect(throws: (any Error).self) {
        _ = try await FixtureRun.seed(.historyMixed, in: bad)
      }
      _ = try await FixtureRun.seed(.historyMixed, in: root.appending(path: "isolated"))
      #expect(try await store.read()?.repository == repo)
      #expect(try queue.entries().map(\.id) == [note.id])
      let normal = InboxService(
        keychain: store,
        client: GitHubClient { _ in
          throw CaptureFailure.offline
        }, queue: queue)
      await normal.resume(onActivation: true)
      #expect(try queue.entries().first?.reason == .offline)
      try await store.remove()
    }
  }
#endif
