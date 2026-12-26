import KnowledgeHubCore
import SwiftUI
import UIKit

struct HistoryView: View {
  let session: SaveSession
  @State var history: CaptureHistory
  var onDiscard: (UUID) -> Void = { _ in }
  @State private var selected: QueueEntry?
  @State private var discardFailed = false
  @State private var cleanupPending = false
  @State private var clearSelection: [UUID]?
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase

  private var clearTitle: String {
    history.demo == nil ? "Clear completed history" : "Delete saved demo captures"
  }

  var body: some View {
    VStack(spacing: 0) {
      SheetHeader(title: history.demo == nil ? "History" : "Demo history") { dismiss() }
      HubPage {
        if history.failed {
          VStack(alignment: .leading, spacing: 8) {
            Label("Couldn’t update history", systemImage: "xmark.circle")
              .font(.headline).foregroundStyle(Hub.error)
            Text("Unlock this iPhone and try again.").font(.subheadline).foregroundStyle(Hub.muted)
          }.hubPanel().padding(.bottom, 16)
        }
        if !history.loaded {
          ProgressView().frame(maxWidth: .infinity)
        } else if history.items.isEmpty && !history.failed {
          Spacer()
          VStack(spacing: 16) {
            Image(systemName: "square.and.arrow.down").font(.largeTitle)
              .frame(width: 82, height: 82).background(Hub.panel, in: Circle())
            Text("No captures yet").font(.title2.bold())
            Text("Notes saved or queued on this iPhone will appear here.")
              .foregroundStyle(Hub.muted)
          }.padding(.horizontal, 24).multilineTextAlignment(.center).frame(maxWidth: .infinity)
          Spacer()
        } else {
          let several = history.items.contains { $0.repository != history.items[0].repository }
          LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(history.items) { item in
              HistoryRow(
                item: item, demo: history.demo,
                showsDestination: item.showsDestination(amongSeveral: several),
                busy: history.retrying.contains(item.id),
                discard: {
                  selected = item
                }
              ) {
                Task { await history.retry(item.id, session: session) }
              }
            }
          }
          if history.items.contains(where: { $0.state == .saved }) {
            Button(clearTitle, systemImage: "trash") { clearSelection = history.savedIDs }
              .disabled(history.clearing)
              .font(.headline).foregroundStyle(Hub.error).frame(maxWidth: .infinity, minHeight: 44)
              .padding(
                .vertical, 12)
          }
        }
      }
    }
    .background(Hub.canvas.ignoresSafeArea())
    .confirmationDialog(
      clearTitle + "?",
      isPresented: Binding(
        get: { clearSelection != nil }, set: { if !$0 { clearSelection = nil } }),
      titleVisibility: .visible, presenting: clearSelection
    ) { ids in
      Button(clearTitle, role: .destructive) {
        Task { await history.clear(ids, session: session, onDiscard: onDiscard) }
      }
    } message: { _ in
      Text(
        history.demo != nil
          ? "Saved demo notes and their files will be deleted from this iPhone. Queued captures will stay."
          : "Only saved receipts on this iPhone will be removed. Pending captures and files in GitHub will stay where they are."
      )
    }
    .alert(
      "Discard from iPhone?",
      isPresented: Binding(
        get: { selected != nil }, set: { if !$0 { selected = nil } }
      ), presenting: selected
    ) { item in
      Button("Keep capture", role: .cancel) {}
      Button(
        item.isUnsent
          ? item.attachment == nil ? "Discard capture" : "Discard capture and file"
          : "Discard anyway", role: .destructive
      ) {
        Task {
          let result = await history.discard(item, session: session)
          if result == .blocked {
            discardFailed = true
          } else {
            onDiscard(item.id)
            cleanupPending = result == .cleanupPending
          }
        }
      }
    } message: { item in
      let file = item.attachment.map { " and its \($0.label) attachment" } ?? ""
      let destination = "\(item.repository.displayName) · \(item.repository.branch)"
      Text(
        history.demo != nil
          ? "This deletes the queued demo note\(file) from this iPhone."
          : item.isUnsent
            ? "This removes the unsent note\(file) for \(destination) from this iPhone. Uplink won’t retry it. Files on GitHub will stay where they are."
            : "Uplink couldn’t confirm that this note\(file) reached GitHub. This may be your only copy. Check \(item.path) in \(destination) first. Uplink won’t retry it. Files on GitHub will stay where they are."
      )
    }
    .alert("Couldn’t finish discarding", isPresented: $discardFailed) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(
        "Check History again. An upload may have started or the local record may be unavailable.")
    }
    .alert("Capture discarded", isPresented: $cleanupPending) {
      Button("OK", role: .cancel) {}
    } message: {
      Text("Uplink won’t retry this upload. Its local attachment couldn’t be removed yet.")
    }
    .announceResult(
      history.announcement,
      active: phase == .active && selected == nil && clearSelection == nil && !discardFailed
        && !cleanupPending
    )
    .task(id: phase) {
      guard phase == .active else { return }
      while !Task.isCancelled {
        await history.reload(session)
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
      }
    }
  }
}

extension QueueEntry {
  /// The user may have to find or restore a file on GitHub. Otherwise the ID-based path is noise.
  var showsPath: Bool {
    guard state != .saved, state != .uploading else { return false }
    return !isUnsent || reason == .missingAttachment
  }

  /// Receipts from before Uplink kept a title have little else to identify them.
  func showsDestination(amongSeveral several: Bool) -> Bool {
    several || state != .saved || summary == nil
  }
}

extension CaptureSummary.Kind {
  /// The second line already names the type of a photo or file.
  fileprivate var icon: (name: String, label: String) {
    switch self {
    case .link: ("link", "Link")
    case .photo: ("photo", "")
    case .file: ("doc", "")
    case .text: ("text.alignleft", "Text")
    }
  }
}

struct HistoryRow: View {
  let item: QueueEntry
  var demo: DemoInbox?
  let showsDestination: Bool
  @State private var showMarkdown = false
  @State private var markdown: String?
  let busy: Bool
  let discard: () -> Void
  let retry: () -> Void

  private var status: (String, String, Color) {
    switch item.state {
    case .queued: ("Queued", "clock", Hub.warning)
    case .uploading: ("Uploading", "arrow.up.circle", Hub.ink)
    case .saved: ("Saved", "checkmark.circle", Hub.success)
    case .paused: ("Paused", "pause.circle", Hub.warning)
    case .failed: ("Failed", "xmark.circle", Hub.error)
    case .conflicted: ("File conflict", "exclamationmark.triangle", Hub.error)
    case .unconfirmed: ("Unconfirmed", "questionmark.circle", Hub.warning)
    }
  }

  private var guidance: String? {
    switch item.state {
    case .queued:
      if demo != nil {
        return
          "Keep Uplink open to finish saving. If you enabled Simulate offline, turn it off in Settings."
      }
      return item.reason == nil ? "Keep Uplink open to resume." : nil
    case .uploading: return "An interrupted upload can take up to two minutes to resume."
    case .saved: return nil
    case .conflicted:
      return busy || item.isCheckingConflict(at: Date()) ? nil : ConflictCheck.guidance
    case .unconfirmed: return "Check the original path and upload if missing."
    case .paused, .failed:
      if item.reason == .authentication || item.reason == .accessDenied {
        return "Check access to this repository in Settings → Update token, then retry."
      }
      return item.reason?.message
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      heading
      if showsDestination {
        Text(verbatim: "\(item.repository.displayName) · \(item.repository.branch)")
          .font(.subheadline).foregroundStyle(Hub.muted)
      }
      if item.showsPath {
        Text(verbatim: item.path).font(Hub.path).textSelection(.enabled)
          .foregroundStyle(Hub.muted)
      }
      if let path = item.attachmentPath {
        Label(
          demo != nil
            ? "Attachment on this iPhone"
            : item.attachmentVerified == true
              ? "Attachment previously verified" : "Attachment pending verification",
          systemImage: "paperclip"
        ).font(.footnote.weight(.medium))
        if item.showsPath {
          Text(verbatim: path).font(Hub.path).textSelection(.enabled).foregroundStyle(
            Hub.muted)
        }
      }
      if let demo, item.state == .saved {
        DisclosureGroup("View Markdown", isExpanded: $showMarkdown) {
          Text(verbatim: markdown ?? "Couldn’t read this demo note.")
            .font(Hub.path).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }.font(.subheadline.weight(.semibold))
          .onChange(of: showMarkdown) {
            markdown = showMarkdown ? try? demo.markdown(item.id) : nil
          }
      }
      if let reason = item.reason, [.queued, .unconfirmed, .conflicted].contains(item.state) {
        Text(reason.message).font(.subheadline).foregroundStyle(Hub.warning)
      }
      if let guidance {
        Text(guidance).font(.subheadline).foregroundStyle(Hub.muted)
      }
      if item.uncertain && (item.state == .paused || item.state == .failed) {
        Text("Save unconfirmed. Checking may upload a missing file.").font(
          .subheadline.weight(.medium))
      }
      if !item.isUnsent, item.attachment != nil, item.state != .uploading && item.state != .saved {
        Text(
          "The file may be on GitHub even if the note is missing."
        )
        .font(.subheadline).foregroundStyle(Hub.muted)
      }
      if item.state == .conflicted {
        ConflictCheck(busy: busy || item.isCheckingConflict(at: Date()), retry: retry)
      } else if [.queued, .unconfirmed, .failed, .paused].contains(item.state) {
        Button(action: retry) {
          HStack {
            if busy { ProgressView() }
            Label(
              busy ? "Checking…" : item.uncertain ? "Check and retry" : "Retry",
              systemImage: "arrow.clockwise")
          }.font(.subheadline.weight(.semibold)).frame(minHeight: 44)
        }.disabled(busy)
      }
      if item.canDiscard(at: Date()) {
        Button("Discard from iPhone", role: .destructive, action: discard)
          .foregroundStyle(Hub.error).font(.subheadline.weight(.semibold))
          .frame(minHeight: 44).disabled(busy)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .hubPanel()
    .contextMenu { Button("Copy path", systemImage: "doc.on.doc", action: copyPath) }
    .accessibilityElement(children: .contain)
  }

  private func copyPath() { UIPasteboard.general.string = item.path }

  private var heading: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let summary = item.summary {
        let icon = summary.kind.icon
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Image(systemName: icon.name).foregroundStyle(Hub.muted)
            .accessibilityLabel(icon.label).accessibilityHidden(icon.label.isEmpty)
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: summary.title).font(.headline).lineLimit(2)
            if let detail = summary.detail {
              Text(verbatim: detail).font(.subheadline).foregroundStyle(Hub.muted).lineLimit(1)
            }
          }
        }
      }
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 6) {
          badge.fixedSize()
          Text(verbatim: "·").foregroundStyle(Hub.muted).accessibilityHidden(true)
          date.fixedSize()
        }
        VStack(alignment: .leading, spacing: 6) {
          badge
          date
        }
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityAction(named: "Copy path", copyPath)
  }

  private var badge: some View {
    Label(status.0, systemImage: status.1).font(.footnote.weight(.semibold)).foregroundStyle(
      status.2)
  }
  private var date: some View {
    Text(item.created, format: .dateTime.year().month(.abbreviated).day().hour().minute())
      .font(.footnote).foregroundStyle(Hub.muted)
  }
}
