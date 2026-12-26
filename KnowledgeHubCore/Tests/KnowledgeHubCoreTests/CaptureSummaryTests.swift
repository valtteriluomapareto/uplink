import Foundation
import Testing
@testable import KnowledgeHubCore

struct CaptureSummaryTests {
  private func summary(_ capture: Capture) throws -> CaptureSummary? {
    let repo = Repository(id: 1, fullName: "example/notes", branch: "main")
    let note = try InboxNote(capture: capture, repository: repo)
    return CaptureSummary(note: note.bytes, id: note.id, attachment: note.attachment?.info)
  }

  @Test(arguments: [
    ("https://example.org/a_", "Page title\nMore", "Page title", "example.org"),
    ("https://example.org/a_", "", "example.org", ""),
    ("Edited text", "", "Edited text", "example.org"),
    ("Edited text", "See https://other.example/?code=1", "See other.example", "example.org"),
  ])
  func sharedLinkShowsItsTitleAndSite(
    text: String, shared: String, title: String, detail: String
  ) throws {
    // A long address must not hide the first line.
    let address = "https://example.org/?token=" + String(repeating: "a", count: 20_000)
    let source = try #require(URL(string: address))
    let result = try summary(
      Capture(text: text, comment: "Private", sharedText: shared, sourceURL: source))
    #expect(result?.kind == .link)
    #expect(result?.title == title)
    #expect(result?.detail ?? "" == detail)
  }

  @Test(arguments: [
    ("First\r\nSecond", "First"),
    ("\n\n    let x = 1\n    let y = 2", "let x = 1"),
    ("---\ntitle: x", "---"),
    ("HTTPS://me:pw@example.org/a?token=1 or app://open?x=1 now", "example.org or open now"),
    ("Broken https://?token=1", "Broken"),
    ("Broken https://example.org&token=1", "Broken example.org"),
    (String(repeating: "🚲", count: 5_000), String(repeating: "🚲", count: 100) + "…"),
  ])
  func textShowsItsFirstLineWithoutAddresses(text: String, title: String) throws {
    let result = try summary(Capture(text: text, comment: "Private"))
    #expect(result?.kind == .text)
    #expect(result?.title == title)
    #expect(result?.detail == nil)
  }

  @Test func pastedLinkShowsItsSite() throws {
    let result = try summary(Capture(text: "https://example.org/a?token=1", comment: "Private"))
    #expect(result?.kind == .link)
    #expect(result?.title == "example.org")
    #expect(result?.detail == nil)
    // Without a site name there is nothing safe to show, including the comment.
    #expect(try summary(Capture(text: "app://?token=1", comment: "Private")) == nil)
  }

  @Test(arguments: [
    "Invoice_2026.pdf", "a](b) [c].txt", #"back\slash.txt"#, "\u{301}accent.txt", "🚲 _ride_.txt",
  ])
  func fileShowsItsOriginalName(_ name: String) throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: "source.csv")
    try Data("a,b".utf8).write(to: url)
    let file = try CaptureQueue(directory: folder).stage(url, as: .file, suggestedName: name)
    let result = try summary(Capture(comment: "Private", attachment: file))
    #expect(result?.kind == .file)
    #expect(result?.title == name)
    #expect(result?.detail == "CSV")

    // Version 1.0 stored a generic label instead of the name.
    let id = UUID()
    let old = Data("---\nid: \"1\"\n---\n\n[Open CSV](\(file.info.relativePath(id)))\n".utf8)
    let unnamed = CaptureSummary(note: old, id: id, attachment: file.info)
    #expect(unnamed?.title == "CSV")
    #expect(unnamed?.detail == nil)
  }
}
