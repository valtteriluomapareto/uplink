import Foundation
import KnowledgeHubCore
import UniformTypeIdentifiers

@MainActor
enum ShareInput {
  private static func webLink(_ providers: [NSItemProvider]) async throws -> Capture? {
    for provider in providers
    where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier)
      && !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    {
      try Task.checkCancellation()
      guard let value = try await string(from: provider, type: .url) else { continue }
      try checkSize(value)
      if let url = try checkedLink(value) {
        return Capture(text: url.absoluteString, sourceURL: url)
      }
    }
    return nil
  }

  /// Beside a link, ignore a repeated URL and never read a document as text.
  private static func text(
    _ providers: [NSItemProvider], beside link: URL? = nil, fallback: () -> String?
  ) async throws -> String? {
    for provider in providers
    where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
      && fileType(provider) == nil
    {
      try Task.checkCancellation()
      if let value = try await string(from: provider, type: .plainText),
        let text = try plainText(value, beside: link)
      {
        return text
      }
    }
    try Task.checkCancellation()
    return try plainText(fallback(), beside: link)
  }

  private static func plainText(_ text: String?, beside link: URL?) throws -> String? {
    try Task.checkCancellation()
    guard let text else { return nil }
    try checkSize(text)
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.prefix(6).lowercased() != "file:/" else { return nil }
    if let url = try checkedLink(text), url == link { return nil }
    return text
  }

  private static func checkSize(_ text: String) throws {
    guard text.utf8.count <= InboxNote.maximumBytes else { throw CaptureFailure.tooLarge }
  }

  private static func checkedLink(_ text: String) throws -> URL? {
    guard let url = try Capture.standaloneLink(text) else { return nil }
    // Percent encoding may make a URL larger than its input.
    try checkSize(url.absoluteString)
    return url
  }

  private static func string(from provider: NSItemProvider, type: UTType) async throws -> String? {
    if type == .url, provider.canLoadObject(ofClass: NSURL.self) {
      let loaded: String? = await withCheckedContinuation { continuation in
        provider.loadObject(ofClass: NSURL.self) { value, _ in
          continuation.resume(returning: (value as? URL)?.absoluteString)
        }
      }
      try Task.checkCancellation()
      if let loaded { return loaded }
    }
    let result: String? = try await withCheckedThrowingContinuation { continuation in
      provider.loadItem(forTypeIdentifier: type.identifier) { value, error in
        let text: String?
        switch value {
        case let url as URL: text = url.absoluteString
        case let string as String: text = string
        case let data as Data:
          guard data.count <= InboxNote.maximumBytes else {
            continuation.resume(throwing: CaptureFailure.tooLarge)
            return
          }
          text = String(data: data, encoding: .utf8)
        default: text = nil
        }
        continuation.resume(returning: error == nil ? text : nil)
      }
    }
    try Task.checkCancellation()
    return result
  }
}

extension ShareInput {
  /// Keep URL and text previews available even before setup. Files require a destination.
  static func sharedCapture(
    _ providers: [NSItemProvider], fallback: @autoclosure () -> String? = nil,
    service: InboxService = .shared
  ) async throws -> Capture {
    try await capture(providers, fallback: fallback(), queue: service.queue) {
      guard try await service.destination() != nil else { throw CaptureFailure.unconfigured }
    }
  }

  static func capture(
    _ providers: [NSItemProvider], fallback: @autoclosure () -> String? = nil,
    queue: CaptureQueue? = InboxService.sharedQueue, allowLarge: Bool = false,
    beforeFile: () async throws -> Void = {}
  ) async throws -> Capture {
    // A shared page may include a preview image, even on a separate provider.
    if var link = try await webLink(providers) {
      link.sharedText =
        try await text(providers, beside: link.sourceURL, fallback: fallback) ?? ""
      return link
    }
    try Task.checkCancellation()
    let files = providers.filter {
      fileType($0) != nil || $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        || (!$0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
          && !$0.hasItemConformingToTypeIdentifier(UTType.url.identifier))
    }
    if !files.isEmpty {
      guard files.count == providers.count, files.count <= Capture.maximumFiles else {
        throw CaptureFailure.multipleAttachments
      }
      // A file URL on its own is neither file bytes nor permission to open a local path.
      let types = try files.map { provider in
        guard let type = fileType(provider) else { throw CaptureFailure.invalidAttachment }
        return type
      }
      try await beforeFile()
      guard let queue else { throw CaptureFailure.storage }
      var attachments: [StagedAttachment] = []
      for (provider, type) in zip(files, types) {
        attachments.append(
          try await stage(provider, type: type, queue: queue, allowLarge: allowLarge))
      }
      return Capture(attachments: attachments)
    }
    guard let body = try await text(providers, fallback: fallback) else {
      throw CaptureFailure.invalidAttachment
    }
    return Capture(text: body)
  }

  private static func stage(
    _ provider: NSItemProvider, type: UTType, queue: CaptureQueue, allowLarge: Bool
  ) async throws -> StagedAttachment {
    let kind = AttachmentInfo.Kind.allCases.first { type.conforms(to: $0.type) } ?? .file
    try Task.checkCancellation()
    let name = provider.suggestedName
    let file: StagedAttachment = try await withCheckedThrowingContinuation { continuation in
      provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
        guard let url, error == nil else {
          continuation.resume(throwing: CaptureFailure.invalidAttachment)
          return
        }
        // The system is free to remove the source as soon as this callback returns.
        continuation.resume(
          with: Result {
            try queue.stage(
              url, as: kind, fallbackExtension: type.preferredFilenameExtension,
              suggestedName: name, allowLarge: allowLarge)
          })
      }
    }
    try Task.checkCancellation()
    return file
  }

  private static func fileType(_ provider: NSItemProvider) -> UTType? {
    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
    let content = types.filter { $0.conforms(to: .data) && !$0.conforms(to: .url) }
    // A concrete document representation wins over a title or a generic data alternative.
    let text: [UTType] = [
      .text, .plainText, .utf8PlainText, .utf16PlainText, .utf16ExternalPlainText, .html, .rtf,
    ]
    if let document = content.first(where: { $0 != .data && !text.contains($0) }) {
      return document
    }
    let ext = (provider.suggestedName as NSString?)?.pathExtension ?? ""
    let namedFile =
      !ext.isEmpty && ext.utf8.count <= 16
      && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    if types.contains(.fileURL) || namedFile {
      return content.contains(.data) ? .data : content.first
    }
    if types.contains(where: { $0.conforms(to: .url) || $0.conforms(to: .text) }) { return nil }
    return content.first
  }
}
