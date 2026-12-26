import Foundation

/// What identifies a capture in History. It outlives the local note, so web addresses are
/// shortened to their site name. The rest can contain private codes.
public struct CaptureSummary: Codable, Equatable, Sendable {
  // An unknown case would make the whole record unreadable. Never rename one.
  public enum Kind: String, Codable, Sendable { case link, photo, file, text }

  public let kind: Kind
  public let title: String
  public let detail: String?

  /// Read the note as InboxNote wrote it. This also covers captures queued by older versions.
  init?(note: Data, id: UUID, attachment: AttachmentInfo?) {
    guard let divider = note.range(of: Data("\n---\n".utf8)) else { return nil }
    // A note can be 1 MB. Only the start of a line matters.
    let limit = 4_096
    let body = String(decoding: note[divider.upperBound...].prefix(limit), as: UTF8.self)
    let lines = body.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
    guard let first = lines.first(where: { !$0.isEmpty }) else { return nil }

    let name: String
    if let attachment {
      let target = "](\(attachment.relativePath(id)))"
      guard first.hasSuffix(target) else { return nil }
      // Drop bytes. A combining mark at the start of the name merges with the bracket.
      let link = first.utf8.dropFirst().dropLast(target.utf8.count)
      let label = Self.unescaped(String(decoding: link, as: UTF8.self))
      // Notes without a filename, including all from version 1.0, have a generic label.
      let unnamed = label == "Open \(attachment.label)"
      name = unnamed ? attachment.label : label
      switch attachment.kind {
      case .jpeg, .png, .heic:
        kind = .photo
        detail = "Photo"
      case .pdf, .file:
        kind = .file
        detail = unnamed ? nil : attachment.label
      }
    } else {
      let field = "source_url: \""
      let header = String(decoding: note[..<divider.lowerBound], as: UTF8.self)
      let source = header.split(separator: "\n").first { $0.hasPrefix(field) }
      let site = Self.shortened(String((source ?? "").dropFirst(field.count).prefix(limit)))
      // Standalone links are stored as <link>.
      let inner = first.hasPrefix("<") ? String(first.dropFirst().dropLast()) : ""
      let isLink = (try? Capture.standaloneLink(inner)) != nil
      name = isLink ? inner : first
      kind = isLink || source != nil ? .link : .text
      detail = site.isEmpty || site == Self.shortened(name) ? nil : site
    }
    let short = Self.shortened(name)
    guard !short.isEmpty else { return nil }
    title = short.count > 100 ? String(short.prefix(100)) + "…" : short
  }

  /// Keep only the host of each web address. Without one, drop the address.
  private static func shortened(_ text: String) -> String {
    text.replacingOccurrences(
      of: #"[a-z][a-z0-9+.-]{0,30}://(?:[^\s/?#]*@)?([\w.-]*)\S*"#, with: "$1",
      options: [.regularExpression, .caseInsensitive]
    ).trimmingCharacters(in: .whitespaces)
  }

  /// Undo InboxNote.linkLabel, which escapes literal backslashes too.
  private static func unescaped(_ label: String) -> String {
    var result = String.UnicodeScalarView()
    var escaping = false
    for scalar in label.unicodeScalars {
      escaping = scalar == "\\" && !escaping
      if !escaping { result.append(scalar) }
    }
    return String(result)
  }
}
