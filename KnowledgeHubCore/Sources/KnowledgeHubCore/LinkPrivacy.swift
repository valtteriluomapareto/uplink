import Foundation

extension Capture {
  /// Only standalone links are interpreted. Foundation can otherwise turn prose into a URL.
  public static func standaloneLink(_ text: String) throws -> URL? {
    let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefix = candidate.prefix(8).lowercased()
    guard prefix.hasPrefix("http://") || prefix == "https://",
      !candidate.contains(where: \.isWhitespace), let url = URL(string: candidate)
    else { return nil }
    try rejectCredentials(url)
    return isWebURL(url) ? url : nil
  }

  private static func rejectCredentials(_ url: URL) throws {
    if url.user != nil || url.password != nil { throw CaptureFailure.linkCredentials }
  }

  public func validateLinkCredentials() throws {
    if let sourceURL { try Self.rejectCredentials(sourceURL) }
    _ = try Self.standaloneLink(text)
    _ = try Self.standaloneLink(comment)
    _ = try Self.standaloneLink(sharedText)
  }

  /// A proposed replacement for explicit review, never a silent rewrite.
  public func cleaningSensitiveLinks() throws -> Capture? {
    if let sourceURL { try Self.rejectCredentials(sourceURL) }
    let source = try sourceURL.flatMap(Self.cleaned) ?? sourceURL
    func replacing(_ field: String) throws -> String {
      var result = field
      if let sourceURL, source != sourceURL {
        result = try Self.cleanCopies(of: sourceURL.absoluteString, in: field)
      }
      guard let link = try Self.standaloneLink(result), let clean = try Self.cleaned(link) else {
        return result
      }
      return Self.codeIndentation(in: result) + clean.absoluteString
    }
    let body = try replacing(text)
    let annotation = try replacing(comment)
    let shared = try replacing(sharedText)
    guard source != sourceURL || body != text || annotation != comment || shared != sharedText
    else { return nil }
    return Capture(
      text: body, comment: annotation, sharedText: shared, sourceURL: source,
      attachments: attachments)
  }

  // The source may also appear inside a redirect URL or quoted in edited prose.
  // Read through appended parameters so we never leave a partial token behind.
  private static func cleanCopies(of source: String, in field: String) throws -> String {
    let pieces = field.components(separatedBy: source)
    var result = pieces[0]
    for piece in pieces.dropFirst() {
      // A redirect's next query item belongs to the outer URL.
      let embedded = result.last == "="
      var suffix = piece.prefix {
        !$0.isWhitespace && !"<>\"".contains($0) && !(embedded && "&#".contains($0))
      }
      while let last = suffix.last, ".,;:!?)]}".contains(last) { suffix.removeLast() }
      guard let url = URL(string: source + suffix), let clean = try cleaned(url) else {
        throw CaptureFailure.invalidCapture
      }
      result += clean.absoluteString
      result += piece[suffix.endIndex...]
    }
    return result
  }

  private static func sensitive(_ field: Substring) -> Bool {
    let raw = String(field.prefix(while: { $0 != "=" }))
    let key = (raw.removingPercentEncoding ?? raw).lowercased().filter {
      $0.isLetter || $0.isNumber
    }
    return [
      "key", "apikey", "auth", "authorization", "sig", "signature", "password", "passwd",
      "secret", "clientsecret", "code", "invite", "invitation", "reset", "session", "sessionid",
      "credential", "jwt", "otp", "ticket", "policy", "keypairid",
    ].contains(key)
      || key.hasSuffix("token") || key.hasSuffix("signature")
      || ["resetcode", "invitecode", "authcode"].contains(key)
      || key.hasPrefix("xamz") || key.hasPrefix("xgoog")
  }

  /// A heading can end in a word like token. Only fields and routes carry parameter names.
  private static func hasSensitiveField(_ fragment: String) -> Bool {
    fragment.contains { "=?&/".contains($0) }
      && fragment.split { "?&/".contains($0) }.contains(where: sensitive)
  }

  private static func isOpaqueFragment(_ fragment: String) -> Bool {
    guard fragment.count >= 20, !fragment.contains(where: \.isWhitespace) else { return false }
    if UUID(uuidString: fragment) != nil { return true }
    // A lowercase, hyphenated section heading is usually a plain document anchor.
    if fragment.contains("-"), fragment.allSatisfy({ $0 == "-" || $0.isLowercase }) { return false }
    // So are short words with at most one number, such as Early_life or issuecomment-123.
    let parts = fragment.split { "-_".contains($0) }
    let numbers = parts.count { $0.allSatisfy(\.isNumber) }
    let words = parts.count { part in
      part.first?.isLetter == true && part.dropFirst().allSatisfy { $0.isLetter && !$0.isUppercase }
    }
    return parts.count < 2 || numbers > 1 || words + numbers < parts.count
      || parts.contains { $0.count > 15 }
  }

  private static func cleaned(_ url: URL) throws -> URL? {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      throw CaptureFailure.invalidCapture
    }
    var changed = false
    if let query = parts.percentEncodedQuery {
      // Preserve the original spelling, order, duplicate keys and escaped delimiters.
      let fields = query.split(separator: "&", omittingEmptySubsequences: false)
      let kept = fields.filter { !sensitive($0) }
      if kept.count != fields.count {
        parts.percentEncodedQuery = kept.isEmpty ? nil : kept.joined(separator: "&")
        changed = true
      }
    }
    if let fragment = parts.fragment,
      hasSensitiveField(fragment) || isOpaqueFragment(fragment)
    {
      parts.fragment = nil
      changed = true
    }
    guard changed else { return nil }
    guard let clean = parts.url else { throw CaptureFailure.invalidCapture }
    return clean
  }
}
