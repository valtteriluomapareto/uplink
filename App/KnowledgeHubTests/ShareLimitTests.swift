import Foundation
import KnowledgeHubCore
import Testing
import UniformTypeIdentifiers
@testable import KnowledgeHub

@MainActor
struct ShareLimitTests {
  @Test func rawUTF8BoundariesAndFinalNoteBudget() async throws {
    let edge = String(repeating: "é", count: 500_000)
    for value in [String(edge.dropLast()) + "a", edge] {
      let capture = try await ShareInput.capture([], fallback: value)
      #expect(capture.text.utf8.count == value.utf8.count)
      let repo = Repository(id: 1, fullName: "example/test", branch: "main")
      #expect(throws: CaptureFailure.tooLarge) {
        _ = try InboxNote(capture: capture, repository: repo)
      }
    }
    await #expect(throws: CaptureFailure.tooLarge) {
      _ = try await ShareInput.capture([], fallback: edge + " ")
    }
    let text = NSItemProvider(object: (" " + edge) as NSString)
    await #expect(throws: CaptureFailure.tooLarge) {
      _ = try await ShareInput.capture([text], fallback: "title")
    }
  }

  @Test func oversizedProviderDataCannotFallThroughToTitle() async {
    for type in [UTType.plainText, .url] {
      let invalid = Data(repeating: 255, count: 1_000_001)
      let provider = NSItemProvider(item: invalid as NSData, typeIdentifier: type.identifier)
      await #expect(throws: CaptureFailure.tooLarge) {
        _ = try await ShareInput.capture([provider], fallback: "title")
      }
    }
  }

  @Test func checkEncodedURLBeforeDisplay() async throws {
    let raw = "https://example.org/" + String(repeating: "é", count: 170_000)
    let link = try #require(URL(string: raw))
    #expect(raw.utf8.count < 1_000_000 && link.absoluteString.utf8.count > 1_000_000)
    for provider in [
      NSItemProvider(object: link as NSURL),
      NSItemProvider(item: Data(raw.utf8) as NSData, typeIdentifier: UTType.url.identifier),
    ] {
      await #expect(throws: CaptureFailure.tooLarge) {
        _ = try await ShareInput.capture([provider], fallback: "title")
      }
    }
  }

  @Test func oversizedTitleIsNotDroppedFromLink() async throws {
    let source = try #require(URL(string: "https://example.org/article"))
    await #expect(throws: CaptureFailure.tooLarge) {
      _ = try await ShareInput.capture(
        [NSItemProvider(object: source as NSURL)],
        fallback: String(repeating: "x", count: 1_000_001))
    }
  }

  @Test func cancellationSkipsFallback() async {
    let task = Task { @MainActor in
      try await ShareInput.capture([], fallback: String(repeating: "x", count: 1_000_001))
    }
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
  }
}
