import Foundation

public struct Repository: Codable, Equatable, Sendable {
  public let id: Int64
  public let fullName: String
  public let branch: String

  public init(id: Int64, fullName: String, branch: String) {
    self.id = id
    self.fullName = fullName
    self.branch = branch
  }
}

public struct GitHubAccount: Codable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let repository: Repository
  public let token: String
  public var description: String { "GitHubAccount(redacted)" }
  public var debugDescription: String { description }

  public init(repository: Repository, token: String) {
    self.repository = repository
    self.token = token
  }
}

public enum CaptureFailure: String, Codable, Error, Equatable, Sendable {
  case invalidAttachment, attachmentTooLarge, multipleAttachments, missingAttachment
  case linkCredentials
  case storage, uploadStorage, invalidCapture, tooLarge, invalidSettings, unconfigured, keychain
  case authentication, accessDenied, unavailable, unsafeDestination, destinationChanged
  case offline, rateLimited, rejected, repositoryNotFound
}

public enum SaveOutcome: Equatable, Sendable {
  /// Read-back confirmation proves the file exists but does not give the creating commit.
  case saved(commit: String?)
  case queued
  case failed(CaptureFailure)
  case conflict
  case unconfirmed
}

/// Freeze all inputs to a single create operation, including the path used for recovery.
public struct InboxNote: Sendable {
  public static let maximumBytes = 1_000_000
  public let id: UUID
  public let created: Date
  public let attachment: StagedAttachment?
  init(entry: QueueEntry, bytes: Data) {
    id = entry.id
    created = entry.created
    attachment = nil
    repository = entry.repository
    path = entry.path
    self.bytes = bytes
  }
  public let repository: Repository
  public let path: String
  public let bytes: Data

  public init(capture: Capture, repository: Repository, id: UUID = UUID(), created: Date = Date())
    throws
  {
    guard capture.attachments.count <= 1 else { throw CaptureFailure.multipleAttachments }
    guard
      capture.attachment != nil
        || !capture.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw CaptureFailure.invalidCapture
    }
    try capture.validateLinkCredentials()
    self.repository = repository
    self.id = id
    self.created = created
    attachment = capture.attachment
    let identifier = id.uuidString.lowercased()
    path = "inbox/\(identifier).md"
    var lines = [
      "---", "id: \"\(identifier)\"", "created: \"\(created.ISO8601Format())\"",
      "author: \"Manual\"", "channel: \"ios-app\"",
    ]
    if let url = capture.sourceURL {
      guard Capture.isWebURL(url) else { throw CaptureFailure.invalidCapture }
      // JSON double-quoted scalars are valid YAML, including query strings and fragments.
      let encoder = JSONEncoder()
      encoder.outputFormatting = .withoutEscapingSlashes
      let quoted = String(decoding: try encoder.encode(url.absoluteString), as: UTF8.self)
      lines.append("source_url: \(quoted)")
    }
    lines += ["category: null", "---", ""]
    if let attachment {
      let name = Self.linkLabel(attachment.displayName)
      let label = name.isEmpty ? "Open \(attachment.info.label)" : name
      lines += ["[\(label)](\(attachment.info.relativePath(id)))", ""]
    }
    for field in capture.markdownFields {
      // GFM can truncate trailing punctuation in bare links. Keep indented code literal.
      if field.first?.isWhitespace == false, let url = try Capture.standaloneLink(field) {
        lines += ["<\(url.absoluteString)>", ""]
      } else {
        lines += [field, ""]
      }
    }
    bytes = Data(lines.joined(separator: "\n").utf8)
    // Keep retry verification within GitHub's inline Contents API response limit.
    guard bytes.count <= Self.maximumBytes else { throw CaptureFailure.tooLarge }
  }

  /// Keep the name on one line and escape what could end the link or format its label.
  /// Compare scalars. A combining mark would otherwise hide a bracket inside one Character.
  static func linkLabel(_ name: String) -> String {
    let visible = name.unicodeScalars.map { scalar -> Unicode.Scalar in
      switch scalar.properties.generalCategory {
      case .control, .lineSeparator, .paragraphSeparator: " "
      default: scalar.properties.isBidiControl ? " " : scalar
      }
    }
    func isWord(_ index: Int) -> Bool {
      visible.indices.contains(index)
        && (visible[index].properties.isAlphabetic || visible[index].properties.numericType != nil)
    }
    var label = String.UnicodeScalarView()
    for (index, scalar) in visible.enumerated() {
      // An underscore inside a word is literal. Leave names like IMG_1234 searchable.
      let emphasis = scalar == "_" && !(isWord(index - 1) && isWord(index + 1))
      if emphasis || "\\`*[]<&~".unicodeScalars.contains(scalar) { label.append("\\") }
      label.append(scalar)
    }
    return String(label).trimmingCharacters(in: .whitespaces)
  }
}

extension Capture {
  /// Validate the whole selection before committing any of its independent notes.
  public func notes(for repository: Repository) throws -> [InboxNote] {
    guard attachments.count <= Self.maximumFiles else { throw CaptureFailure.multipleAttachments }
    if attachments.isEmpty { return [try InboxNote(capture: self, repository: repository)] }
    return try attachments.map { file in
      try InboxNote(
        capture: Capture(
          text: text, comment: comment, sharedText: sharedText, sourceURL: sourceURL,
          attachment: file),
        repository: repository)
    }
  }

  public static func isWebURL(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else {
      return false
    }
    return ["http", "https"].contains(scheme) && url.user == nil && url.password == nil
  }
}
