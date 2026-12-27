import SwiftUI

@main
struct KnowledgeHubApp: App {
  init() {
    UploadActivity.shared.register()
    ShareRefresh.register()
  }

  private let previewPrivacy = PreviewPrivacy()

  #if DEBUG && targetEnvironment(simulator)
    private let launch = ControlLaunch.parse(Array(CommandLine.arguments.dropFirst()))
  #endif

  var body: some Scene {
    WindowGroup {
      #if DEBUG && targetEnvironment(simulator)
        launch.root { InboxRoot() }
      #else
        InboxRoot()
      #endif
    }
  }
}

private struct InboxRoot: View {
  @State private var service: InboxService?
  @State private var failed = false

  var body: some View {
    if let service {
      MainCapture(editor: CaptureEditor(service: service)) { self.service = $0 }
        .id(ObjectIdentifier(service))
    } else if failed {
      ContentUnavailableView {
        Label("Can’t open inbox", systemImage: "lock")
      } description: {
        Text("Unlock this iPhone and try again.")
      } actions: {
        Button("Try again", action: open)
      }
    } else {
      ProgressView().task { open() }
    }
  }

  private func open() {
    do { service = try InboxService.current() } catch { failed = true }
  }
}

private struct MainCapture: View {
  @Environment(\.scenePhase) private var phase
  @State var editor: CaptureEditor
  let switchInbox: (InboxService) -> Void
  @State private var allowLargeDemoFiles = false
  @State private var showingSources = false
  @State private var showingHistory = false
  @State private var settings: SettingsIntent?

  var body: some View {
    CaptureView(
      editor: editor, settings: { settings = $0 }, history: { showingHistory = true },
      attach: { showingSources = true }
    )
    .modifier(
      AttachmentPicker(
        editor: editor, showingSources: $showingSources, allowLargeDemoFiles: allowLargeDemoFiles)
    )
    .sheet(isPresented: $showingHistory) {
      HistoryView(
        session: editor.session, history: CaptureHistory(service: editor.service),
        onDiscard: editor.discarded)
    }
    .onChange(of: phase) {
      if phase == .background { editor.service.requestRefresh() }
    }
    .task(id: phase == .active && settings == nil) {
      guard phase == .active && settings == nil else { return }
      await editor.refresh()
      await withDiscardingTaskGroup { tasks in
        var first = true
        while !Task.isCancelled {
          // A slow transfer must not block the next scheduling scan.
          tasks.addTask { [first, editor] in
            await editor.resumeUploads(onActivation: first)
          }
          first = false
          do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
      }
    }
    .sheet(item: $settings) { intent in
      if let demo = editor.service.demo {
        DemoSettings(demo: demo, allowLarge: $allowLargeDemoFiles) { switchInbox(.shared) }
      } else {
        SettingsView(
          setup: RepositorySetup(repository: editor.repository, service: editor.service),
          intent: intent, enterDemo: editor.needsSetup ? switchInbox : nil)
      }
    }
  }
}
