import Foundation
import Testing
@testable import KnowledgeHubCore

struct LinkPrivacyTests {
  @Test func preserveOrdinaryFields() throws {
    let source = try #require(
      URL(string: "https://example.org/a?x=a%26b&TO%4Ben=x&x=+%2B&token=&sig=abc#part"))
    let link = "https://example.org/b?y=1&X-Amz-Signature=demo#access_token=hidden"
    let draft = Capture(text: link, comment: "Unchanged + 📝", sourceURL: source)
    let clean = try #require(try draft.cleaningSensitiveLinks())
    #expect(clean.sourceURL?.absoluteString == "https://example.org/a?x=a%26b&x=+%2B#part")
    #expect(clean.text == "https://example.org/b?y=1")
    #expect(clean.comment == draft.comment)
    #expect(try clean.cleaningSensitiveLinks() == nil)
    let note = try InboxNote(
      capture: clean, repository: Repository(id: 1, fullName: "example/notes", branch: "main"))
    let actual = String(decoding: note.bytes, as: UTF8.self)
    #expect(actual.contains("source_url: \"https://example.org/a?x=a%26b&x=+%2B#part\""))
    #expect(actual.hasSuffix("\n\n<https://example.org/b?y=1>\n\nUnchanged + 📝\n"))
  }

  @Test func editedSharedSourceDoesNotReturnInText() throws {
    let source = try #require(URL(string: "https://example.org/?reset_token=demo"))
    let draft = Capture(
      text: "Read \(source.absoluteString) tomorrow", comment: "Reminder", sourceURL: source)
    let clean = try #require(try draft.cleaningSensitiveLinks())
    #expect(clean.text == "Read https://example.org/ tomorrow")
    #expect(clean.sourceURL?.absoluteString == "https://example.org/")
  }

  @Test func sharedTextGetsTheSameReview() throws {
    let source = try #require(URL(string: "https://example.org/?reset_token=demo"))
    let draft = Capture(
      text: source.absoluteString, sharedText: "Read \(source.absoluteString) tomorrow",
      sourceURL: source)
    #expect(
      try draft.cleaningSensitiveLinks()?.sharedText == "Read https://example.org/ tomorrow")
    let link = Capture(text: "Body", sharedText: "https://example.net/?token=demo")
    #expect(try link.cleaningSensitiveLinks()?.sharedText == "https://example.net/")
    let credentials = Capture(text: "Body", sharedText: "https://me:pass@example.net/")
    #expect(throws: CaptureFailure.linkCredentials) { try credentials.validateLinkCredentials() }
  }

  @Test func sharedSourceInsideEditedLinks() throws {
    let source = try #require(URL(string: "https://example.org/p?token=demo"))
    let redirect = "https://example.net/go?url=\(source.absoluteString)"
    let cleanRedirect = "https://example.net/go?url=https://example.org/p"
    let draft = Capture(
      text: redirect, comment: "Read (\(source.absoluteString)Extra&x=3) today.", sourceURL: source)
    let clean = try #require(try draft.cleaningSensitiveLinks())
    #expect(clean.text == cleanRedirect)
    #expect(clean.comment == "Read (https://example.org/p?x=3) today.")
    let note = try InboxNote(
      capture: clean, repository: Repository(id: 1, fullName: "example/notes", branch: "main"))
    let actual = String(decoding: note.bytes, as: UTF8.self)
    #expect(!actual.contains("demo"))
    #expect(!actual.contains("Extra"))
    let swapped = Capture(
      text: source.absoluteString + "&x=3", comment: redirect, sourceURL: source)
    let result = try #require(try swapped.cleaningSensitiveLinks())
    #expect(result.text == "https://example.org/p?x=3")
    #expect(result.comment == cleanRedirect)
  }

  @Test func repeatedSharedSourceKeepsOuterQuery() throws {
    let source = try #require(URL(string: "https://example.org/p?token=demo"))
    let link = source.absoluteString
    let draft = Capture(
      text: "https://example.net/go?url=\(link)&next=\(link)&x=3",
      comment: "\(link)&next=\(link)", sourceURL: source)
    let clean = try #require(try draft.cleaningSensitiveLinks())
    #expect(
      clean.text
        == "https://example.net/go?url=https://example.org/p&next=https://example.org/p&x=3")
    #expect(clean.comment == "https://example.org/p?next=https://example.org/p")
    let note = try InboxNote(
      capture: clean, repository: Repository(id: 1, fullName: "example/notes", branch: "main"))
    #expect(!String(decoding: note.bytes, as: UTF8.self).contains("demo"))
  }

  @Test func ordinaryProseAndAnchorsRemainIntact() throws {
    for value in [
      "https://example.org/path@me?person=a@b.org#part", "https://example.org/page?x=+%2B&x=a%26b",
      "https://example.org/#installation-instructions", "https://example.org/ is useful",
      "Email me @ work",
      "https://someone@example.org/ is a URL example",
    ] {
      let draft = Capture(text: value)
      #expect(try draft.cleaningSensitiveLinks() == nil)
      _ = try InboxNote(
        capture: draft, repository: Repository(id: 1, fullName: "example/notes", branch: "main"))
    }
  }

  @Test func riskyFragmentsAndUserInfo() throws {
    for fragment in ["#access_token=dummy", "#/login?code=example", "#abcdefghijklmnopqrstuvwx"] {
      let draft = Capture(text: "https://example.org/" + fragment)
      #expect(try draft.cleaningSensitiveLinks()?.text == "https://example.org/")
    }
    let source = try #require(URL(string: "https://someone@example.org"))
    #expect(throws: CaptureFailure.linkCredentials) {
      try Capture(text: "Edited", sourceURL: source).cleaningSensitiveLinks()
    }
  }

  @Test(arguments: [
    "Early_life_and_education", "browser_compatibility", "step-2-install-the-dependencies",
    "issuecomment-1234567890", "Käyttöönotto_ja_asetukset", "code", "authorization",
    "verify-the-signature", "creating-a-personal-access-token",
  ])
  func readableAnchorsNeedNoReview(fragment: String) throws {
    let link = try #require(URL(string: "https://example.org/guide#" + fragment))
    #expect(try Capture(text: link.absoluteString).cleaningSensitiveLinks() == nil)
  }

  @Test(arguments: [
    "id_ABCDEFGHIJKLMNOPQRSTUVWX", "sk-proj-AbCdEfGhIjKlMnOpQrStUv",
    "ghp_abcdefghijklmnopqrstuvwxyzabcdefghij", "team-1234567890-abcdefghijklmnop",
    "eyJhbGciOi-eyJzdWIiOi-abcdefgh", "eyJhbGciOi.eyJzdWIiOi.abcdefgh",
    "ABCDE-12345-FGHIJ-67890-KLMNO", "123456-789012-345678-901234",
    "deadbeef-abcd-abcd-abcd-abcdefabcdef", "deadbeef-1234-4321-8888-123456789012",
    "550e8400-e29b-41d4-a716-446655440000",
    "id_12345678901234567890", "/reset/abc123", "code=1",
  ])
  func secretLikeFragmentsStillNeedReview(fragment: String) throws {
    let draft = Capture(text: "https://example.org/#" + fragment)
    #expect(try draft.cleaningSensitiveLinks()?.text == "https://example.org/")
  }
}
