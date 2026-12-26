import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct AttachmentInfo: Codable, Sendable {
  public enum Kind: String, Codable, CaseIterable, Sendable {
    case jpeg = "jpg", png, heic, pdf, file

    public var type: UTType {
      switch self {
      case .jpeg: .jpeg
      case .png: .png
      case .heic: .heic
      case .pdf: .pdf
      case .file: .data
      }
    }
  }

  public static let limit = 10_000_000
  public static let largeLimit = 40_000_000
  public let kind: Kind
  public let size: Int
  let digest: Data
  public var requiresApp: Bool { size > 1_000_000 }
  private let suffix: String?

  // Only a short extension can cross into a repository path, including after decoding.
  private static func normalized(_ suffix: String?) -> String {
    guard let suffix, (1...16).contains(suffix.utf8.count),
      suffix.utf8.allSatisfy({
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
      })
    else { return "bin" }
    return suffix.lowercased()
  }

  private var fileExtension: String { kind == .file ? Self.normalized(suffix) : kind.rawValue }

  public var label: String { kind == .jpeg ? "JPEG" : fileExtension.uppercased() }

  public func relativePath(_ id: UUID) -> String {
    "assets/\(id.uuidString.lowercased()).\(fileExtension)"
  }

  func matches(_ data: Data) -> Bool {
    data.count == size && Data(SHA256.hash(data: data)) == digest
  }

  init(kind hint: Kind, url: URL, size: Int, digest: Data, suffix: String?) throws {
    switch hint {
    case .pdf:
      guard let document = CGPDFDocument(url as CFURL), document.numberOfPages > 0 else {
        throw CaptureFailure.invalidAttachment
      }
      kind = .pdf
    case .jpeg, .png, .heic:
      // Use the staged bytes for the link extension. Recognition is not an integrity check.
      let type = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(CGImageSourceGetType)
      kind = [Kind.jpeg, .png, .heic].first { $0.type.identifier == type as String? } ?? .file
    case .file:
      kind = .file
    }
    self.suffix = kind == .file ? Self.normalized(suffix) : nil
    self.size = size
    self.digest = digest
  }
}

/// The provider URL expires when its callback returns. Only this protected draft outlives it.
public final class StagedAttachment: Identifiable, Sendable {
  public let info: AttachmentInfo
  /// For the open draft and its note text. Paths and queue metadata use AttachmentInfo instead.
  public let displayName: String
  let url: URL

  init(info: AttachmentInfo, url: URL, displayName: String) {
    self.displayName = displayName
    self.info = info
    self.url = url
  }
  /// The extension may be suspended before deinit. The queue owns a separate link.
  public func discardDraft() { try? FileManager.default.removeItem(at: url) }

  deinit { discardDraft() }
}

extension CaptureQueue {
  public func stage(
    _ url: URL, as kind: AttachmentInfo.Kind, fallbackExtension: String? = nil,
    suggestedName: String? = nil, allowLarge: Bool = false
  ) throws -> StagedAttachment {
    let source: FileHandle
    let size: Int
    do {
      guard url.isFileURL,
        try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
      else { throw CaptureFailure.invalidAttachment }
      source = try FileHandle(forReadingFrom: url)
      let length = try source.seekToEnd()
      guard length > 0 else { throw CaptureFailure.invalidAttachment }
      guard length <= (allowLarge ? AttachmentInfo.largeLimit : AttachmentInfo.limit) else {
        throw CaptureFailure.attachmentTooLarge
      }
      size = Int(length)
      try source.seek(toOffset: 0)
    } catch let failure as CaptureFailure { throw failure } catch {
      throw CaptureFailure.invalidAttachment
    }
    defer { try? source.close() }
    let target = directory.appending(path: UUID().uuidString + ".draft")
    let digest: Data
    do {
      try locked { try persist(Data(), at: target) }
      let output = try FileHandle(forWritingTo: target)
      defer { try? output.close() }
      digest = try AttachmentInfo.copyChunks(source, size: size) {
        try output.write(contentsOf: $0)
      }
      try output.synchronize()
    } catch {
      try? FileManager.default.removeItem(at: target)
      try Task.checkCancellation()
      throw error as? CaptureFailure ?? .storage
    }
    do {
      try Task.checkCancellation()
      let ext = url.pathExtension.isEmpty ? fallbackExtension : url.pathExtension
      let known = ext.flatMap { UTType(filenameExtension: $0) }.flatMap { type in
        AttachmentInfo.Kind.allCases.first { $0 != .file && type.conforms(to: $0.type) }
      }
      let info = try AttachmentInfo(
        kind: kind == .file ? known ?? .file : kind,
        url: target, size: size, digest: digest, suffix: ext)
      let name = suggestedName.map { ($0 as NSString).lastPathComponent } ?? ""
      return StagedAttachment(
        info: info, url: target, displayName: name.isEmpty ? url.lastPathComponent : name)
    } catch {
      try? FileManager.default.removeItem(at: target)
      throw error
    }
  }

  func payload(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".blob") }
}

extension CaptureQueue {
  /// An extension can be terminated before deinit or between the two local writes.
  /// The app supplies timestamps so the share extension never links that API.
  public func cleanAbandonedFiles(
    now: Date = Date(), keeping active: StagedAttachment? = nil,
    modificationDate: (URL) throws -> Date?
  ) throws {
    try cleanAbandonedFiles(
      now: now, keeping: active.map { [$0] } ?? [], modificationDate: modificationDate)
  }

  public func cleanAbandonedFiles(
    now: Date = Date(), keeping active: [StagedAttachment],
    modificationDate: (URL) throws -> Date?
  ) throws {
    let manager = FileManager.default
    guard manager.fileExists(atPath: directory.path) else { return }
    let urls = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [])
    for url in urls where ["draft", "blob", "upload"].contains(url.pathExtension) {
      guard !active.contains(where: { $0.url.lastPathComponent == url.lastPathComponent }),
        let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
        let date = try? modificationDate(url),
        now.timeIntervalSince(date) > 86_400
      else { continue }
      try locked {
        if url.pathExtension == "blob" {
          do {
            guard try read(id).state == .saved, demoRoot == nil else { return }
          } catch CocoaError.fileReadNoSuchFile {
            // The extension exited before creating a record.
          } catch { return }
        }
        try? manager.removeItem(at: url)
      }
    }
  }
}
