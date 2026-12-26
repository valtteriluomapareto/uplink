import KnowledgeHubCore
import SwiftUI

struct CaptureView: View {
  @Bindable var editor: CaptureEditor
  var settings: ((SettingsIntent) -> Void)?
  var history: (() -> Void)?
  var attach: (() -> Void)?
  var close: (() -> Void)?
  @State private var copied = false
  @State private var confirmLeave = false
  @State private var operation: Task<Void, Never>?
  private enum Field { case shared, text, comment }
  @FocusState private var editing: Field?

  private var demo: Bool { editor.service.demo != nil }
  private var sharing: Bool { close != nil }
  private var batch: Bool { editor.draft.attachments.count > 1 }
  private var queueOnly: Bool {
    demo && sharing && (batch || editor.draft.attachment?.info.requiresApp == true)
  }
  private var saving: Bool { editor.session.state == .saving }

  @Environment(\.scenePhase) private var phase
  @Environment(\.dynamicTypeSize) private var typeSize

  private var composing: Bool {
    editor.loaded && !editor.needsSetup && !editor.session.checkingConflict
      && (editor.session.state == .ready || saving)
  }

  private var title: String {
    if !sharing { return "New capture" }
    if batch { return "Save files" }
    if editor.draft.attachment != nil { return "Save attachment" }
    return editor.draft.sourceURL == nil ? "Save text" : "Save link"
  }

  var body: some View {
    GeometryReader { proxy in
      let compact = editing != nil && proxy.size.height < 410
      let inlineDestination = typeSize.isAccessibilitySize || proxy.size.height < 300
      VStack(spacing: 0) {
        if sharing {
          SheetHeader(
            title: editing == nil || typeSize.isAccessibilitySize ? nil : title, action: leave)
        }
        if demo {
          Label("Demo · On this iPhone only", systemImage: "iphone")
            .font(.footnote.weight(.semibold)).foregroundStyle(Hub.warning)
            .padding(.vertical, 7).frame(maxWidth: .infinity).background(Hub.warning.opacity(0.08))
        }
        HubPage {
          if let review = editor.linkReview {
            reviewLinks(review)
          } else if !editor.loaded {
            Spacer()
            ProgressView().frame(maxWidth: .infinity)
            Spacer()
          } else if editor.needsSetup, let settings {
            welcome { settings(.open) }
          } else {
            if !sharing { appHeader(compact: compact) }
            if sharing && editor.needsSetup {
              shareSetup
            } else {
              switch editor.session.state {
              case .saving where editor.session.checkingConflict: conflict
              case .ready, .saving:
                if !sharing, !saving, let history, editor.uploads.title != nil {
                  UploadStatusButton(summary: editor.uploads, openHistory: history)
                    .padding(.bottom, editing == nil ? 22 : 16)
                }
                if !batch, !demo, !sharing, saving, let file = editor.draft.attachment,
                  file.info.requiresApp
                {
                  largeUpload(file)
                } else {
                  compose(compact: compact)
                }
                if inlineDestination {
                  VStack(spacing: 12) {
                    destination(compact: false)
                    saveError
                    copyButton
                  }.padding(.top, 16)
                }
              case .finished(.queued) where batch || editor.session.sendingFiles: batchReceipt
              case .finished(.saved): receipt
              case .finished(let outcome) where demo: demoRecovery(queued: outcome == .queued)
              case .finished(.conflict): conflict
              case .finished(let outcome): recovery(outcome)
              }
            }
          }
        }
        if composing && editor.linkReview == nil {
          VStack(spacing: editing == nil ? 12 : 0) {
            HubRule()
            if !inlineDestination { destination(compact: editing != nil).lineLimit(1) }
            if !inlineDestination { saveError }
            saveAction
            if !inlineDestination && editing == nil { copyButton }
          }
          .padding(.horizontal, 20).padding(.bottom, editing == nil ? 12 : 10)
          .foregroundStyle(Hub.ink).buttonStyle(.plain)
        }
      }
    }
    .background {
      Hub.canvas.ignoresSafeArea()
    }
    .onChange(of: editor.draft.markdown) { copied = false }
    // The scene phase stays in the background while the share extension is on screen.
    .announceResult(
      editor.session.announcement, active: (sharing || phase == .active) && !confirmLeave
    )
    .onDisappear { cancel() }
    .alert(sharing ? "Close this capture?" : "Start a new capture?", isPresented: $confirmLeave) {
      Button("Cancel", role: .cancel) {}
      Button(sharing ? "Close" : "Start over", role: .destructive) { finish() }
    } message: {
      if saving {
        Text(
          "The save may still finish. If the note was queued, it will resume when you open Uplink."
        )
      } else {
        Text("Your unsaved changes will be lost.")
      }
    }
  }

  @ViewBuilder private func welcome(_ connect: @escaping () -> Void) -> some View {
    if editor.hasHistory, let history {
      RoundButton(title: "History", icon: "clock.arrow.circlepath", action: history)
        .frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 16)
    }
    Spacer(minLength: 24)
    VStack(spacing: 16) {
      Image("Drive").resizable().frame(width: 128, height: 128).accessibilityHidden(true)
      Brand(display: true).accessibilityAddTraits(.isHeader)
      Text(
        editor.uploads.title != nil
          ? "Connect your private repository to resume matching captures."
          : "Save links, notes and files to your\nprivate GitHub repository."
      )
      .foregroundStyle(Hub.muted).multilineTextAlignment(.center).frame(maxWidth: 324)
    }.frame(maxWidth: .infinity)
    Spacer(minLength: 24)
    if let history, editor.uploads.title != nil {
      UploadStatusButton(summary: editor.uploads, openHistory: history).padding(.bottom, 12)
    }
    MainAction(title: "Connect to GitHub", action: connect)
  }

  private func appHeader(compact: Bool) -> some View {
    HStack(spacing: 8) {
      if compact {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
        Spacer()
        attachButton
      } else {
        Brand()
        Spacer(minLength: 0)
        if editing != nil { attachButton }
        if let history {
          RoundButton(title: "History", icon: "clock.arrow.circlepath", action: history).disabled(
            saving)
        }
        if let settings {
          RoundButton(title: "Settings", icon: "gearshape", action: { settings(.open) }).disabled(
            saving)
        }
      }
    }
    .padding(.top, compact ? 4 : 20)
    .padding(.bottom, compact ? 8 : 24)
  }

  @ViewBuilder private var attachButton: some View {
    if let attach {
      if let id = editor.picking {
        ProgressView()
        Button("Cancel") { editor.finishPicking(id, attachments: []) }
          .frame(minHeight: 44).accessibilityLabel("Cancel attachment import")
      } else {
        RoundButton(title: "Attach photos or files", icon: "paperclip") {
          editing = nil
          attach()
        }.disabled(saving)
      }
    }
  }

  @ViewBuilder private var shareSetup: some View {
    Text("Connect to GitHub first").font(.title.bold()).accessibilityAddTraits(.isHeader)

    Label(
      "Open Uplink and connect a private repository. Then share this item again.",
      systemImage: "lock"
    ).foregroundStyle(Hub.muted).padding(.vertical, 16)
    if let url = editor.draft.sourceURL {
      Label {
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: url.host() ?? "Link").font(.headline)
          Text(verbatim: url.absoluteString).font(.subheadline).foregroundStyle(Hub.muted)
            .lineLimit(3)
        }
      } icon: {
        Image(systemName: "link")
      }
      .padding(16).frame(maxWidth: .infinity, alignment: .leading)
      .background(Hub.panel, in: RoundedRectangle(cornerRadius: 16))
    }
    Spacer(minLength: 24)
    MainAction(title: "Done", action: leave)
  }

  private func cancel() {
    operation?.cancel()
    editor.session.cancel()
  }

  private func leave() {
    if editor.protectShareDraft { confirmLeave = true } else { finish() }
  }

  private func finish() {
    cancel()
    if let close { close() } else { editor.startOver() }
  }

  private func largeUpload(_ file: StagedAttachment) -> some View {
    VStack(alignment: .leading, spacing: 24) {
      Text("Saving to GitHub").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
      AttachmentLabel(file: file).hubPanel()
      VStack(alignment: .leading, spacing: 12) {
        Label("Large file upload", systemImage: "square.and.arrow.up")
          .font(.subheadline.weight(.semibold)).foregroundStyle(Hub.ink)
        Text("You can switch apps while uploading. Keep your iPhone unlocked.")
        Text("If the upload stops, reopen Uplink to resume it.")
      }.foregroundStyle(Hub.muted)
    }
  }

  private func compose(compact: Bool) -> some View {
    VStack(alignment: .leading, spacing: compact ? 12 : 24) {
      if editing == nil {
        HStack {
          Text(title).font(sharing ? .title.bold() : .largeTitle.bold())
            .accessibilityAddTraits(.isHeader)
          Spacer()
          attachButton
        }
      }
      if !editor.draft.attachments.isEmpty {
        VStack(alignment: .leading, spacing: 12) {
          if batch {
            Text("\(editor.draft.attachments.count) files").font(.headline)
            Text("Each file gets its own note with the same text and comment.")
              .font(.subheadline).foregroundStyle(Hub.muted)
          }
          ForEach(editor.draft.attachments) { file in
            if batch { HubRule() }
            HStack {
              AttachmentLabel(file: file)
              if attach != nil {
                RoundButton(title: "Remove \(file.displayName)", icon: "xmark") {
                  editor.removeAttachment(file)
                }
              }
            }
          }
        }.hubPanel()
        if queueOnly {
          Label("Open Uplink to finish saving locally.", systemImage: "clock")
            .font(.subheadline).foregroundStyle(Hub.warning)
        } else if sharing && (batch || editor.draft.attachment?.info.requiresApp == true) {
          Label("Keep this sheet open for immediate upload.", systemImage: "arrow.up.circle")
            .font(.subheadline).foregroundStyle(Hub.muted)
        }
      }
      if let source = editor.draft.sourceURL {
        sourceField(source)
      } else if !sharing || editor.draft.attachment == nil {
        field(.text, text: $editor.draft.text, compact: compact)
      }
      field(.comment, text: $editor.draft.comment, compact: compact)
      if editor.readError {
        Text(
          demo ? "This demo inbox is unavailable. Reopen Uplink." : CaptureFailure.keychain.message
        ).font(.subheadline)
      } else if sharing && editor.destination == nil {
        Text(
          "Open Uplink to connect a private repository, then share again. Closing will discard your changes."
        )
        .font(.subheadline).foregroundStyle(Hub.muted)
      }
    }
    .disabled(saving)
  }

  private func field(_ field: Field, text: Binding<String>, compact: Bool) -> some View {
    let source = field == .text
    let label = source ? "Link or text" : "Comment"
    return VStack(alignment: .leading, spacing: compact ? 8 : 12) {
      if !source || !compact {
        HStack(spacing: 8) {
          Text(label).font(.subheadline.weight(.semibold))
          if !source { Text("Optional").font(.footnote) }
        }.foregroundStyle(Hub.muted)
      }
      TextField(
        label, text: text,
        prompt: Text(source ? "Paste a link or type a note…" : "Why save this?").foregroundColor(
          Hub.muted),
        axis: .vertical
      )
      .focused($editing, equals: field)
      .font(source && !compact ? .title2 : .body).lineSpacing(2)
      .lineLimit(1...(source ? 9 : 6))
      .accessibilityLabel(source ? "Link or text" : "Comment, optional")
      .padding(.bottom, compact ? 10 : 16)
      .overlay(alignment: .bottom) {
        (editing == field ? Hub.ink : Hub.divider).frame(height: editing == field ? 2 : 1)
      }
    }
  }

  @ViewBuilder private func destination(compact: Bool) -> some View {
    if let repo = editor.destination {
      let label = RepositoryLabel(repository: repo, compact: compact)
      if let settings, !saving {
        Button(action: { settings(.open) }) {
          HStack(spacing: 8) {
            label
            Image(systemName: "chevron.right").font(.footnote)
          }.frame(maxWidth: .infinity, minHeight: compact ? 44 : 56).contentShape(Rectangle())
        }
      } else {
        label.frame(maxWidth: .infinity, minHeight: compact ? 36 : 56)
      }
    }
  }

  @ViewBuilder private var saveError: some View {
    if let failure = editor.session.lastError, !saving, editing == nil {
      if editor.session.queuedFileCount > 0 {
        Text(
          "Some files were queued separately. Check them in History. Only the remaining files are shown."
        )
        .font(.subheadline)
      }
      Label(
        failure.inlineMessage,
        systemImage: "xmark.circle"
      ).font(.subheadline).foregroundStyle(Hub.error)
    }
  }

  private func reviewLinks(_ review: CaptureEditor.LinkReview) -> some View {
    VStack(alignment: .leading, spacing: 16) {
      Label("Review private link details", systemImage: "lock.shield")
        .font(.title2.bold()).accessibilityAddTraits(.isHeader)
      Text(
        demo
          ? "This link may grant access. Removing private details may stop the link from working."
          : "This link may grant access. GitHub keeps saved details in its history. Removing them may stop the link from working."
      )
      .foregroundStyle(Hub.muted)
      VStack(alignment: .leading, spacing: 8) {
        Text("After removal").font(.headline)
        if let source = review.clean.sourceURL, source.absoluteString != review.clean.text {
          Text("Source").font(.subheadline.bold())
          Text(verbatim: source.absoluteString)
        }
        Text(verbatim: review.clean.markdown)
      }.font(.subheadline).frame(maxWidth: .infinity, alignment: .leading).hubPanel()
      RepositoryLabel(repository: review.destination)
      MainAction(title: queueOnly ? "Remove details and queue" : "Remove details and save") {
        operation = Task { await editor.resolve(review, remove: true) }
      }
      Button(queueOnly ? "Queue original" : "Save original", role: .destructive) {
        operation = Task { await editor.resolve(review, remove: false) }
      }.frame(maxWidth: .infinity, minHeight: 44)
      Button("Cancel") { editor.linkReview = nil }.frame(maxWidth: .infinity, minHeight: 44)
    }.padding(.vertical, 20)
  }

  @ViewBuilder private var saveAction: some View {
    if editor.destination != nil {
      MainAction(
        title: saving
          ? "Saving…"
          : queueOnly ? "Queue on iPhone" : demo ? "Save to demo inbox" : "Save to GitHub",
        icon: "square.and.arrow.down", busy: saving
      ) {
        editing = nil
        operation = Task { await editor.save() }
      }.disabled(!editor.canSave)
    } else if editor.readError {
      MainAction(title: "Try again", icon: "arrow.clockwise") {
        operation = Task { await editor.refresh() }
      }
    } else if let settings {
      MainAction(title: "Connect to GitHub", action: { settings(.open) })
    } else if sharing {
      MainAction(title: "Done", action: leave)
    }
  }

  private func sourceField(_ url: URL) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      Label {
        Text(verbatim: url.host() ?? "Link").font(.headline)
      } icon: {
        Image(systemName: "link")
      }
      if editor.hasSharedText {
        TextField("Title or shared text", text: $editor.draft.sharedText, axis: .vertical)
          .focused($editing, equals: .shared)
          .accessibilityLabel("Title or shared text, optional")
          .lineLimit(1...5)
        HubRule()
      }
      TextField("Link or text", text: $editor.draft.text, axis: .vertical)
        .focused($editing, equals: .text)
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        .font(.subheadline).foregroundStyle(Hub.muted).lineLimit(1...5)
      if editor.draft.text != url.absoluteString {
        HubRule()
        Text(
          demo ? "Original source included in demo note" : "Original source included in GitHub note"
        ).font(.footnote.weight(.semibold))
        let source = Text(verbatim: url.absoluteString).font(.footnote).foregroundStyle(Hub.muted)
        if editor.offersCopy {
          source.textSelection(.enabled)
          sourceCopyHint
        } else {
          source
        }
      }
    }.hubPanel()
  }

  private var sourceCopyHint: some View {
    Text("Copy Markdown includes your edits and comment. Copy the original source separately.")
      .font(.footnote).foregroundStyle(Hub.muted)
  }

  @ViewBuilder private var copyButton: some View {
    if editor.offersCopy {
      Button {
        copied = editor.copyMarkdown(to: .general)
      } label: {
        Text(copied ? "Copied" : "Copy Markdown")
          .font(.headline).frame(maxWidth: .infinity, minHeight: 56)
          .background(Hub.panel, in: RoundedRectangle(cornerRadius: 12))
      }.disabled(editor.draft.markdown.isEmpty)
        .accessibilityHint("Available on this iPhone for two minutes.")
    }
  }

  @ViewBuilder private var batchReceipt: some View {
    Spacer(minLength: 16)
    VStack(spacing: 16) {
      Image(systemName: "tray.and.arrow.down").font(.largeTitle)
      let saved = editor.session.savedFiles.count
      let total = editor.session.queuedFileCount
      if editor.session.sendingFiles {
        Text(batch ? "\(saved) of \(total) files saved" : "Uploading file")
          .font(.title.bold()).accessibilityAddTraits(.isHeader)
        ProgressView().tint(Hub.ink)
        Text(
          "Queued on this iPhone. Tap Done to close. Uploads may pause until iOS runs a background refresh or you open Uplink."
        )
        .foregroundStyle(Hub.muted)
      } else {
        Text(saved == 0 ? "Queued \(total) files" : "\(saved) of \(total) files saved")
          .font(.title.bold()).accessibilityAddTraits(.isHeader)
        if !sharing {
          ProgressView(value: Double(saved), total: Double(total)).tint(Hub.ink)
        }
        Text(
          sharing && demo
            ? "Open Uplink to finish saving locally."
            : "Check each file’s progress in History. If saving stops, reopen Uplink."
        ).foregroundStyle(Hub.muted)
      }
      if let history {
        Button("View History", action: history).font(.headline).frame(minHeight: 44)
      }
    }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
    Spacer(minLength: 24)
    MainAction(title: sharing ? "Done" : "New capture", action: finish)
  }

  @ViewBuilder private var receipt: some View {
    Spacer(minLength: 16)
    VStack(spacing: 16) {
      Image(systemName: "checkmark.circle")
        .font(.largeTitle).foregroundStyle(Hub.success)
        .frame(width: 82, height: 82).background(Hub.panel, in: Circle())
      Text(demo ? "Saved to demo inbox" : "Saved to GitHub")
        .font(.title.bold()).accessibilityAddTraits(.isHeader)
      if batch, let history {
        Text("\(editor.session.queuedFileCount) files saved").foregroundStyle(Hub.muted)
        Button("View History", action: history).font(.headline).frame(minHeight: 44)
      } else if let repo = editor.destination {
        Label("\(repo.displayName) · \(repo.branch) / inbox", systemImage: "lock")
          .font(.subheadline).foregroundStyle(Hub.muted)
      }
    }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
    Spacer(minLength: 24)
    MainAction(title: sharing ? "Done" : "New capture", action: finish)
  }

  @ViewBuilder private func demoRecovery(queued: Bool) -> some View {
    Spacer(minLength: 20)
    VStack(spacing: 16) {
      Image(systemName: queued ? "clock" : "exclamationmark.circle")
        .font(.largeTitle).foregroundStyle(Hub.warning)
      Text(queued ? "Queued in demo inbox" : "Can’t confirm demo save")
        .font(.title.bold()).accessibilityAddTraits(.isHeader)
      Text(
        queued
          ? "Open Uplink and make sure Simulate offline is off in demo settings. Check History for the saved note."
          : "Check demo History in Uplink before saving this capture again."
      )
      .foregroundStyle(Hub.muted)
    }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
    Spacer(minLength: 24)
    MainAction(title: sharing ? "Done" : "New capture", action: finish)
  }

  @ViewBuilder private var conflict: some View {
    let checking = editor.session.checkingConflict
    VStack(alignment: .leading, spacing: 16) {
      Label(
        checking ? "Checking the original paths" : "File conflict",
        systemImage: checking ? "arrow.clockwise" : "exclamationmark.triangle"
      )
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(checking ? Hub.ink : Hub.error)
      .accessibilityAddTraits(.isHeader)
      if let attachment = editor.draft.attachment {
        Text("\(attachment.info.label) attachment").font(.title.bold())
      } else {
        Text(verbatim: editor.draft.markdown).font(.title.bold()).lineLimit(4)
      }
      Text(checking ? "Uplink will compare the existing files first." : ConflictCheck.guidance)
        .foregroundStyle(Hub.muted)
      if let failure = editor.session.lastError {
        Text(failure.message).font(.subheadline).foregroundStyle(Hub.warning)
      }
      if let note = editor.session.note {
        VStack(alignment: .leading, spacing: 6) {
          if let repo = editor.destination {
            Text(verbatim: "\(repo.displayName) · \(repo.branch)").font(.headline)
          }
          HubRule()
          if let attachment = note.attachment?.info {
            Text("Attachment").font(.footnote)
            Text(verbatim: "inbox/" + attachment.relativePath(note.id))
              .font(Hub.path).textSelection(.enabled)
          }
          Text("Note").font(.footnote)
          Text(verbatim: note.path).font(Hub.path).textSelection(.enabled)
        }.hubPanel()
      }
      if let source = editor.draft.sourceURL, source.absoluteString != editor.draft.text {
        Text("Copy the original source separately.").font(.footnote)
        Text(verbatim: source.absoluteString).font(.subheadline).textSelection(.enabled)
      }
      Text("Kept on this iPhone.").font(.subheadline).foregroundStyle(Hub.muted)
    }
    Spacer(minLength: 20)
    if queueOnly {
      Text("Open Uplink → History to check the original files after repair.")
        .foregroundStyle(Hub.muted)
    } else {
      ConflictCheck(busy: checking) {
        operation = Task { await editor.session.retry() }
      }
    }
    copyButton.padding(.top, 10)
    if !checking {
      Button(sharing ? "Done" : "New capture", action: finish)
        .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
    }
  }

  private var preview: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let file = editor.draft.attachment { AttachmentLabel(file: file) }
      if let url = editor.draft.sourceURL {
        Label {
          Text(verbatim: url.host() ?? "Link").font(.headline)
        } icon: {
          Image(systemName: "link")
        }
        Text(verbatim: url.absoluteString).font(.subheadline).foregroundStyle(Hub.muted)
          .textSelection(.enabled)
        if editor.draft.text != url.absoluteString {
          sourceCopyHint
        }
        HubRule()
      }
      let preview =
        editor.draft.text == editor.draft.sourceURL?.absoluteString
        ? Capture(comment: editor.draft.comment, sharedText: editor.draft.sharedText).markdown
        : editor.draft.markdown
      if !preview.isEmpty { Text(verbatim: preview).lineLimit(6).textSelection(.enabled) }
    }.hubPanel().padding(.vertical, 16)
  }

  @ViewBuilder private var originalDestination: some View {
    if let repo = editor.destination {
      VStack(alignment: .leading, spacing: 4) {
        Text("Original destination").font(.footnote.weight(.medium)).foregroundStyle(Hub.muted)
        RepositoryLabel(repository: repo)
      }.hubPanel()
    }
  }

  @ViewBuilder private var paths: some View {
    if let note = editor.session.note {
      if let attachment = note.attachment?.info {
        Text(verbatim: "inbox/" + attachment.relativePath(note.id))
          .font(Hub.path).foregroundStyle(Hub.muted).textSelection(.enabled)
      }
      Text(verbatim: note.path).font(Hub.path).foregroundStyle(Hub.muted).textSelection(.enabled)
        .padding(.top, 8)
    }
  }

  @ViewBuilder private func recovery(_ outcome: SaveOutcome) -> some View {
    if let repo = editor.destination {
      let guidance = RecoveryGuidance(
        outcome: outcome, reason: editor.session.lastError, repository: repo,
        connected: editor.repository,
        sharing: sharing, queueOnly: queueOnly)
      let queued = outcome == .queued
      let uncertain = outcome == .unconfirmed
      let paused = editor.session.lastError == .destinationChanged
      VStack(alignment: .leading, spacing: 20) {
        Label(
          uncertain
            ? "Save unconfirmed"
            : queued ? "Queued on this iPhone" : paused ? "Upload paused" : "Couldn’t save",
          systemImage: uncertain
            ? "questionmark.circle" : queued ? "clock" : paused ? "pause.circle" : "xmark.circle"
        ).font(.subheadline.weight(.semibold))
          .foregroundStyle(queued || uncertain || paused ? Hub.warning : Hub.error)
        Text(verbatim: guidance.title).font(.title.bold()).accessibilityAddTraits(.isHeader)
        if uncertain {
          Text(
            editor.draft.attachment == nil
              ? "Your note may already be on GitHub."
              : "Your attachment may already be on GitHub.")
        }
        if !guidance.detail.isEmpty {
          Text(verbatim: guidance.detail).foregroundStyle(Hub.muted)
        }
        originalDestination
        if uncertain || editor.session.lastError == .missingAttachment {
          paths
          Text("Checking can upload a missing file. A different file is never overwritten.")
            .font(.subheadline).foregroundStyle(Hub.muted)
        } else {
          Text("This capture is stored on your iPhone.").font(.subheadline).foregroundStyle(
            Hub.muted)
        }
        if !queued {
          DisclosureGroup("Capture details") { preview }
        }
      }
      Spacer(minLength: 20)
      VStack(spacing: 10) {
        recoveryAction(guidance.action)
        copyButton
        if guidance.action != .finish {
          Button(sharing ? "Done" : "New capture", action: finish)
            .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
        } else if guidance.canRetryOffline {
          Button("Try again") { operation = Task { await editor.session.retry() } }
            .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
        }
      }
    }
  }

  @ViewBuilder private func recoveryAction(_ action: RecoveryGuidance.Action) -> some View {
    switch action {
    case .settings(let intent):
      if let settings {
        MainAction(title: intent.rawValue) { settings(intent) }
      }
    case .retry, .checkAndRetry:
      MainAction(
        title: action == .checkAndRetry ? "Check and retry" : "Try again", icon: "arrow.clockwise"
      ) {
        operation = Task { await editor.session.retry() }
      }
    case .finish:
      MainAction(title: sharing ? "Done" : "New capture", action: finish)
    }
  }
}

private struct AttachmentLabel: View {
  let file: StagedAttachment

  var body: some View {
    let info = file.info
    HStack(spacing: 12) {
      Image(systemName: info.kind == .file || info.kind == .pdf ? "doc.text" : "photo")
        .font(.title2).fixedSize().frame(minWidth: 28).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(verbatim: file.displayName).font(.headline).lineLimit(2).truncationMode(.middle)
        Text(
          verbatim: info.label + " · "
            + ByteCountFormatter.string(fromByteCount: Int64(info.size), countStyle: .file)
        )
        .font(.subheadline).foregroundStyle(Hub.muted)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}
