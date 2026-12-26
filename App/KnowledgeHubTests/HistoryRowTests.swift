import Foundation
import Testing
@testable import KnowledgeHub
@testable import KnowledgeHubCore

struct HistoryRowTests {
  private func entry(
    _ state: QueueEntry.State, reason: CaptureFailure? = nil, sent: Bool = false,
    verified: Bool? = nil, uncertain: Bool = false
  ) -> QueueEntry {
    QueueEntry(
      id: UUID(), created: Date(timeIntervalSince1970: 0),
      repository: Repository(id: 1, fullName: "example/notes", branch: "main"), state: state,
      reason: reason, attachmentVerified: verified, remotePossible: sent, uncertain: uncertain)
  }

  @Test func ordinaryRowsHideThePath() {
    #expect(!entry(.saved, sent: true).showsPath)
    #expect(!entry(.uploading, sent: true).showsPath)
    #expect(!entry(.queued, reason: .offline).showsPath)
    #expect(!entry(.paused, reason: .authentication).showsPath)
    #expect(!entry(.failed, reason: .rejected).showsPath)
  }

  @Test func recoveryRowsShowThePath() {
    #expect(entry(.unconfirmed, sent: true, uncertain: true).showsPath)
    #expect(entry(.conflicted, sent: true).showsPath)
    #expect(entry(.paused, reason: .accessDenied, sent: true, uncertain: true).showsPath)
    // The file is on GitHub. Creating its note was refused.
    #expect(entry(.paused, reason: .accessDenied, sent: true, verified: true).showsPath)
    #expect(entry(.failed, reason: .missingAttachment).showsPath)
  }
}
