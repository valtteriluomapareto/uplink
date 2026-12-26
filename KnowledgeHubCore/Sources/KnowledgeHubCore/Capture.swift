import Foundation

/// A draft from the editor or the iOS share sheet.
public struct Capture: Sendable {
  public var text: String
  public var comment: String
  /// The title or text an app shares together with a link.
  public var sharedText: String
  public let sourceURL: URL?
  public static let maximumFiles = 10
  public let attachments: [StagedAttachment]
  public var attachment: StagedAttachment? { attachments.first }

  public init(
    text: String = "", comment: String = "", sharedText: String = "", sourceURL: URL? = nil,
    attachment: StagedAttachment? = nil
  ) {
    self.init(
      text: text, comment: comment, sharedText: sharedText, sourceURL: sourceURL,
      attachments: attachment.map { [$0] } ?? [])
  }

  public init(
    text: String = "", comment: String = "", sharedText: String = "", sourceURL: URL? = nil,
    attachments: [StagedAttachment]
  ) {
    self.text = text
    self.comment = comment
    self.sharedText = sharedText
    self.sourceURL = sourceURL
    self.attachments = attachments
  }

  /// Copy the visible text without adding the autolink syntax used for storage.
  public var markdown: String {
    markdownFields.joined(separator: "\n\n")
  }

  var markdownFields: [String] {
    [sharedText, text, comment].compactMap { field in
      let value = field.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !value.isEmpty else { return nil }
      return Self.codeIndentation(in: field) + value
    }
  }

  /// Four columns start a Markdown code block, even after leading blank lines.
  static func codeIndentation(in field: String) -> String {
    let leading = field.prefix(while: \.isWhitespace)
    let start = leading.lastIndex(where: \.isNewline).map { leading.index(after: $0) }
    let indent = leading[(start ?? leading.startIndex)...]
    guard indent.hasPrefix("    ") || indent.prefix(4).contains("\t") else { return "" }
    return String(indent)
  }
}
