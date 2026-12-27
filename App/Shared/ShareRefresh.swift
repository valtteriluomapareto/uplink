import BackgroundTasks
import Foundation

#if UPLINK_APP
  import UIKit
#endif

enum ShareRefresh {
  static var identifier: String {
    let bundle = Bundle.main.bundleIdentifier ?? ""
    let app = bundle.hasSuffix(".share") ? String(bundle.dropLast(".share".count)) : bundle
    return app + ".shared-files"
  }

  // Submitting the same identifier coalesces batches. Allow a terminated extension’s
  // two-minute claim to expire. A denied request never blocks immediate delivery.
  static func schedule() {
    let request = BGAppRefreshTaskRequest(identifier: identifier)
    request.earliestBeginDate = Date(timeIntervalSinceNow: 130)
    try? BGTaskScheduler.shared.submit(request)
  }

  #if UPLINK_APP
    @MainActor static func register() {
      BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
        nonisolated(unsafe) let delivered = task
        MainActor.assumeIsolated {
          run(delivered)
        }
      }
    }

    @MainActor private static func run(_ task: BGTask) {
      let work = Task {
        guard UIApplication.shared.isProtectedDataAvailable else {
          schedule()
          task.setTaskCompleted(success: false)
          return
        }
        let success = await InboxService.shared.refreshUnfinished()
        // A locked phone hides the queue, so the pass cannot tell whether work is left.
        if !UIApplication.shared.isProtectedDataAvailable { schedule() }
        task.expirationHandler = nil
        task.setTaskCompleted(success: success && !Task.isCancelled)
      }
      task.expirationHandler = { work.cancel() }
    }
  #endif
}
