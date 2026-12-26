import Foundation
import KnowledgeHubCore
import Testing
import UIKit

struct ShareExtensionTests {
  @MainActor @Test func installedBrandAndIcon() throws {
    let app = Bundle.main
    let plugIns = try #require(app.builtInPlugInsURL)
    let share = try #require(Bundle(url: plugIns.appending(path: "KnowledgeHubShare.appex")))
    let icons = try #require(app.infoDictionary?["CFBundleIcons"] as? [String: Any])
    let primary = try #require(icons["CFBundlePrimaryIcon"] as? [String: Any])
    #expect(primary["CFBundleIconName"] as? String == "AppIcon")
    for bundle in [app, share] {
      #expect(bundle.infoDictionary?["CFBundleDisplayName"] as? String == "Uplink")
      for style in [UIUserInterfaceStyle.light, .dark] {
        let traits = UITraitCollection(userInterfaceStyle: style)
        #expect(UIImage(named: "Wordmark", in: bundle, compatibleWith: traits) != nil)
      }
    }
  }

  @Test func appEmbedsMatchingShareExtension() throws {
    let app = Bundle.main
    let plugIns = try #require(app.builtInPlugInsURL)
    let share = try #require(Bundle(url: plugIns.appending(path: "KnowledgeHubShare.appex")))
    let identifier = try #require(app.bundleIdentifier)
    let permitted = app.infoDictionary?["BGTaskSchedulerPermittedIdentifiers"] as? [String]
    #expect(permitted?.contains(identifier + ".upload.*") == true)
    let modes = app.infoDictionary?["UIBackgroundModes"] as? [String]
    #expect(modes?.contains("processing") == true)
    #expect(modes?.contains("fetch") == true)
    #expect(permitted?.contains(identifier + ".shared-files") == true)
    #expect(share.bundleIdentifier == identifier + ".share")
    for key in ["CFBundleVersion", "CFBundleShortVersionString"] {
      let value = try #require(app.infoDictionary?[key] as? String)
      #expect(share.infoDictionary?[key] as? String == value)
    }

    let config = try #require(share.infoDictionary?["NSExtension"] as? [String: Any])
    #expect(config["NSExtensionPointIdentifier"] as? String == "com.apple.share-services")
    #expect(
      config["NSExtensionPrincipalClass"] as? String == "KnowledgeHubShare.ShareViewController")
    let attributes = try #require(config["NSExtensionAttributes"] as? [String: Any])
    let rules = try #require(attributes["NSExtensionActivationRule"] as? [String: Any])
    #expect(rules["NSExtensionActivationSupportsImageWithMaxCount"] as? Int == Capture.maximumFiles)
    #expect(rules["NSExtensionActivationSupportsFileWithMaxCount"] as? Int == Capture.maximumFiles)
    #expect(rules["NSExtensionActivationSupportsText"] as? Bool == true)
    #expect(rules["NSExtensionActivationSupportsWebURLWithMaxCount"] as? Int == 1)
  }
}
