import Foundation
import Testing
@testable import KnowledgeHubCore

struct MarkdownTests {
  let repo = Repository(id: 1, fullName: "example/notes", branch: "main")

  private func document(_ draft: Capture) throws -> String {
    String(decoding: try InboxNote(capture: draft, repository: repo).bytes, as: UTF8.self)
  }

  @Test(arguments: [
    "https://example.org/watch?v=abc_", "https://example.org/path)",
    "http://example.org/file?x=a%26b&b=+%2B#ending_",
    "https://example.org/faq?a=1&copy;&amp;&b=2#part)",
  ])
  func completeWebTargetOnlyInSavedMarkdown(_ target: String) throws {
    let source = try #require(URL(string: target))
    for draft in [
      Capture(text: target, sourceURL: source), Capture(text: "  \(target)\n"),
    ] {
      let actual = try document(draft)
      #expect(actual.hasSuffix("\n\n<\(target)>\n"))
      #expect(actual.contains("source_url: \"\(target)\"") == (draft.sourceURL != nil))
      #expect(draft.markdown == target)
    }
  }

  @Test func angleCharactersCannotEscapeTheSavedAutolink() throws {
    let draft = Capture(text: "https://example.org/a><b")
    let actual = try document(draft)
    #expect(actual.hasSuffix("\n\n<https://example.org/a%3E%3Cb>\n"))
    #expect(draft.markdown == "https://example.org/a><b")
  }

  @Test func codeIndentationWinsOverLinkFormattingAndSurvivesCleanup() throws {
    let target = "https://example.org/watch?v=abc_"
    for indentation in ["    ", "\t", "  \t", "      "] {
      let draft = Capture(
        text: " \r\n\(indentation)\(target)&token=demo#access_token=hidden\n",
        comment: "\n\(indentation)first  \n    second  \n")
      let clean = try #require(try draft.cleaningSensitiveLinks())
      let expected = "\(indentation)\(target)\n\n\(indentation)first  \n    second"
      #expect(clean.markdown == expected)
      #expect(try document(clean).hasSuffix("\n\n\(expected)\n"))
    }
  }

  @Test func editedProseRetainsItsSourceAndInternalLineBreaks() throws {
    let source = try #require(URL(string: "https://example.org/original_"))
    let body = "Pyörä 📝  \nRead \(source.absoluteString) tomorrow."
    let draft = Capture(text: "  \(body)\n", comment: "  One thought ", sourceURL: source)
    let actual = try document(draft)
    #expect(actual.contains("source_url: \"\(source.absoluteString)\""))
    #expect(actual.hasSuffix("\n\n\(body)\n\nOne thought\n"))
    #expect(draft.markdown == body + "\n\nOne thought")
  }

  @Test func sharedTextPrecedesItsLink() throws {
    let source = try #require(URL(string: "https://example.org/path_"))
    let draft = Capture(
      text: source.absoluteString, comment: "Compare", sharedText: " Pyörän säädöt\n",
      sourceURL: source)
    let note = try document(draft)
    #expect(note.hasSuffix("\n\nPyörän säädöt\n\n<https://example.org/path_>\n\nCompare\n"))
    #expect(draft.markdown == "Pyörän säädöt\n\nhttps://example.org/path_\n\nCompare")
    #expect(try draft.notes(for: repo).count == 1)
  }

  @Test func attachmentAndSanitizedCommentLinkStaySeparate() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appending(path: "sample.csv")
    try Data("a,b\n".utf8).write(to: file)
    let attachment = try CaptureQueue(directory: directory).stage(file, as: .file)
    let target = "https://example.org/path)"
    let draft = Capture(comment: "\(target)?token=demo", attachment: attachment)
    let clean = try #require(try draft.cleaningSensitiveLinks())
    let note = try InboxNote(capture: clean, repository: repo)
    let path = "assets/\(note.id.uuidString.lowercased()).csv"
    #expect(
      String(decoding: note.bytes, as: UTF8.self).hasSuffix(
        "\n\n[sample.csv](\(path))\n\n<\(target)>\n"))
    #expect(clean.markdown == target)
  }

  @Test(arguments: [
    ("Timetable 2026.csv", "Timetable 2026.csv"),
    ("Pyörä – hinnasto.pdf", "Pyörä – hinnasto.pdf"),
    ("IMG_1234.jpg", "IMG_1234.jpg"),
    ("__init__.py", "\\_\\_init\\_\\_.py"),
    ("a](https://example.org) [b.pdf", "a\\](https://example.org) \\[b.pdf"),
    ("back\\slash *`<b>&~.md", "back\\\\slash \\*\\`\\<b>\\&\\~.md"),
    ("two\r\nlines\u{2028}\u{202E}.txt", "two  lines  .txt"),
    ("]\u{301}.txt", "\\]\u{301}.txt"),
    ("👩‍🚀.heic", "👩‍🚀.heic"),
    (" \n ", ""),
  ])
  func fileNameCannotEscapeItsLink(name: String, label: String) {
    #expect(InboxNote.linkLabel(name) == label)
  }

  @Test func eachFileNoteUsesItsOwnName() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appending(path: "provider.csv")
    try Data("a,b\n".utf8).write(to: file)
    let queue = CaptureQueue(directory: directory)
    let names = ["First [1].csv", "Second", "\n"]
    let files = try names.map { try queue.stage(file, as: .file, suggestedName: $0) }
    let notes = try Capture(comment: "Both", attachments: files).notes(for: repo)
    let labels = ["First \\[1\\].csv", "Second", "Open CSV"]
    for (note, label) in zip(notes, labels) {
      let path = "assets/\(note.id.uuidString.lowercased()).csv"
      #expect(
        String(decoding: note.bytes, as: UTF8.self).hasSuffix("\n\n[\(label)](\(path))\n\nBoth\n"))
    }
  }

  @Test func autolinkMarkupCountsTowardByteLimit() throws {
    let target = "https://example.org/path)"
    let overhead =
      try InboxNote(capture: Capture(text: "x", comment: "y"), repository: repo).bytes.count - 2
    let padding = String(repeating: "x", count: 1_000_000 - overhead - target.utf8.count - 2)
    let note = try InboxNote(capture: Capture(text: target, comment: padding), repository: repo)
    #expect(note.bytes.count == 1_000_000)
    #expect(throws: CaptureFailure.tooLarge) {
      try InboxNote(capture: Capture(text: target, comment: padding + "x"), repository: repo)
    }
  }
}
