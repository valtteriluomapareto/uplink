# Contributing to Uplink

## Local setup

Use macOS with full Xcode and an iOS simulator runtime. CI selects the exact Xcode
version in [.xcode-version](.xcode-version). Locally, use that version or a newer
compatible release. Check the selection with `xcodebuild -version`.

Install SwiftLint with `brew install swiftlint`. The scripts use the selected Xcode's
`xcrun swift-format`. No package generator, credentials or signing team are needed
for simulator development. For an iPhone, choose the same development team for the
app and extension. Keep the extension identifier equal to the app identifier plus
`.share` if you change the app identifier for signing.

## Verification

Run from the repository root.

| Command | What it covers |
| --- | --- |
| `scripts/lint-check.sh` | Read-only formatting and strict SwiftLint checks |
| `scripts/lint-fix.sh` | Applies safe lint fixes, reformats Swift, then checks the result |
| `scripts/verify.sh quick` | Lint plus Swift Testing for the core package on macOS |
| `scripts/verify.sh full` | Quick checks, Debug simulator tests and an unsigned iOS Release build |

The default simulator is iPhone 17 on the latest installed runtime. To select a
different installed simulator, list available devices and supply its identifier.

```sh
xcrun simctl list devices available
SIMULATOR_DESTINATION='platform=iOS Simulator,id=YOUR-UDID' scripts/verify.sh full
```

Reports go under `build/check.*`. The [CI workflow](.github/workflows/ci.yml) runs
the full command for pull requests and pushes to main. It retains failure reports
for seven days. The Release build checks packaging and skips device signing.

## Debug simulator controls

Use a dedicated booted iPhone simulator with no personal data. These commands
need Xcode, Python 3.9 or newer and a Debug simulator build. Select one device
by its full UDID from the list. Never use a shared or production device.

~~~sh
xcrun simctl list devices available
export HUB_SIMULATOR_UDID="<simulator-udid>"
# If the dedicated simulator is shut down, boot it first.
xcrun simctl bootstatus "$HUB_SIMULATOR_UDID" -b
xcodebuild -project App/KnowledgeHub.xcodeproj -scheme KnowledgeHub \
  -configuration Debug -derivedDataPath build/DerivedData \
  -destination "platform=iOS Simulator,id=$HUB_SIMULATOR_UDID" build
xcrun simctl install "$HUB_SIMULATOR_UDID" \
  build/DerivedData/Build/Products/Debug-iphonesimulator/KnowledgeHub.app
scripts/hub.sh launch --fixture history-mixed
scripts/hub.sh wait ready --timeout 15
scripts/hub.sh state
scripts/hub.sh shot --fixture history-mixed
~~~

| Fixture | Initial screen |
| --- | --- |
| **new-capture** | Connected editor with a sample note and comment |
| **saved** | Confirmed save through a simulated GitHub receipt |
| **history-mixed** | A queued file, an unconfirmed text and a saved link in descending time order |
| **repository-picker** | Two private repositories, neither selected |
| **attachment-large** | Shared editor with a generated 2.4 MB PDF |
| **save-unconfirmed** | Lost GitHub response, one pending note and Check and retry |

Launch and shot each restart the app with a fresh run ID. They clear only the
synthetic temporary directory. They discard interactions in the previous run.
Each fixture uses an in-memory account, simulated requests and a private queue.
Share mode exercises the actual editor in the app, without an extension host.
A normal launch without control flags resumes normal storage and delivery.

State prints the initial presentation snapshot. It includes a schema version,
run ID, fixture, screen, readiness and applicable counts, outcome or selection
flag. It does not track subsequent edits. Backgrounding or closing a fixture
invalidates readiness. Wait polls with a bounded timeout (1–120 seconds).
A missing target, stale or malformed snapshot, inactive window, failed launch,
failed export or timeout returns nonzero. Check the Debug installation and
relaunch. Unknown or repeated control flags open an isolated error screen.

Shot exports only the matching active app window, excluding the system status
bar. Backgrounding revokes export for that run, even after reactivation.
The printed PNG path is unique to the run. Review the image locally.
Ignore previous outputs on failure. Launch records and images stay in ignored
**build/hub/** outside CI reports. Delete that directory to clear local results.
The next fixture launch clears simulator scratch data. Uninstall the app on
the disposable simulator when finished to remove its temporary container.

If you change the app identifier for signing, export `HUB_BUNDLE_ID` with
the exact identifier before using `hub.sh`. The default is
`dev.valtteriluoma.knowledgehub`. Launch records are scoped to that app and
device. The wait timeout includes simulator discovery and process checks.

## Screenshot batches

Use the dedicated booted simulator described above. The batch command builds
and installs Debug once, then runs the same isolated shot operation for each
fixture. It reads the bundle ID from the build and rejects a conflicting
`HUB_BUNDLE_ID` or stale installed executable or Debug library.

~~~sh
scripts/screenshots.sh --list                   # no simulator needed
export HUB_SIMULATOR_UDID="<iPhone-17-UDID>"
scripts/screenshots.sh                          # all six screens
scripts/screenshots.sh new-capture history-mixed # only these two
HUB_SIMULATOR_UDID="<iPhone-17-Pro-Max-UDID>" scripts/screenshots.sh --store
~~~

Each successful batch prints a new directory under ignored
`build/screenshots/`. Use the printed directory, never a partial or older run.
The manifest records the runtime, profile, locale and raw PNG checksums.
A failed launch, timeout, invalid image or size mismatch fails the batch.

| Profile | Native portrait PNGs in `raw/` | Other output |
| --- | --- | --- |
| Design, iPhone 17 | 1206 × 2622 | Website PNGs in `web/`, 402 × 874 and 804 × 1748 with an `@2x` suffix |
| Store, iPhone 17 Pro Max | 1320 × 2868 | Four sources in order, new capture, attachment, History and saved |

Shots use light appearance, standard text size, US English and UTC.
The recovery screen includes a newly generated note ID. The share previews
show the shared editor without the host app. They do not test extension
presentation, input providers or signed storage. Inspect the content,
wrapping and controls against the current app before copying selected PNGs
into documentation or a website. Keep alt text in sync. The scripts do not
publish images or include them in CI failure reports.

## App Store graphics

Use the Store simulator above for a fresh set. If you already have a complete
Store batch, pass its directory to reuse the original captures without a
simulator. No additional fonts, device assets or publishing credentials are
needed. The compositor uses macOS AppKit and the system font.

~~~sh
# Capture the four native screens and frame all four in one command.
HUB_SIMULATOR_UDID="<iPhone-17-Pro-Max-UDID>" scripts/appstore.sh

# Or review a single preview before generating the full set from the same raws.
batch=$(HUB_SIMULATOR_UDID="<iPhone-17-Pro-Max-UDID>" scripts/screenshots.sh --store)
scripts/appstore.sh --preview "$batch"
scripts/appstore.sh "$batch"
~~~

The graphics command checks the Store profile, locale, order and checksums
in the batch manifest. It prints a new `graphics-*/en-US/` folder inside
the batch, or a separate `preview-*/en-US/` for the first image only.
Preview checks all four checksums but decodes and frames only the first
screen. Run the full command to validate all image dimensions. Both modes
leave `raw/` intact. A failed rerun never updates an earlier set.

The numbered files are opaque 1320 × 2868 PNGs. Edit the headlines and
colors in `scripts/StoreGraphics.swift`. Review the preview at thumbnail
size, then inspect every full image for accurate copy, legibility, privacy
and device frame alignment. Check [Apple’s screenshot specifications](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/)
before distribution. These commands do not call App Store Connect.

## Release versions

The shared Xcode project setting `MARKETING_VERSION` supplies the app and
extension version. In **Actions → Bump Version**, choose patch, minor or major
on `main`. Open a pull request from the link in the run summary and review the
project diff. The action never updates an existing branch.

Run `python3 scripts/version.py` to print it. For a deliberate
release bump use `python3 scripts/version.py --bump patch`, substituting
`minor`, `major` or a higher explicit version such as `1.1.0` as appropriate.
Review the project diff and commit the change before requesting a build.

Keep build numbers independent. Rebuilding the same marketing version does
not need a version bump. Full verification compares the Release app and
extension against the project and checks that their build numbers match.

See the [App Store guide](docs/app-store.md) for the protected draft
workflow, listing files, screenshot refresh and private review setup.

### Signed archive privacy check

Run `python3 scripts/check_privacy.py "/path/to/Archive.xcarchive/Products/Applications/KnowledgeHub.app"`
on the candidate archive. Only the app reads file modification dates when
cleaning up abandoned files in the App Group. The check pairs the app’s
File Timestamp declaration with C617.1 and inspects both executables for the
two Foundation imports used by cleanup. This covers that specific regression.
Review the complete Xcode privacy report and signed bundles separately under
[#5](https://github.com/valtteriluomapareto/uplink/issues/5).

## TestFlight releases

After push CI passes on `main`, open **Actions → Deploy to TestFlight → Run workflow**
and select `main`. The workflow checks the selected commit and creates a single
`testflight-<full commit SHA>` tag. Repeating the request leaves the tag in place.
The deploy step confirms the tag exists. Other branches skip the job.
Follow the **TestFlight** workflow in
Xcode Cloud for the archive result and check processing in App Store Connect.

Configure the existing Xcode Cloud archive for **TestFlight and App Store**
and add the Internal Testers group as a TestFlight post-action. This keeps
the tested build eligible for App Review. Use only a `testflight-` tag prefix
as the automatic start condition. Leave branch and pull request triggers off.
Anyone who can create or move a matching tag can bypass the button’s CI check.
Reserve this prefix for the workflow. If a build fails, check the exact commit
in Cloud and retry there instead of deleting or moving its tag.

The app declares `ITSAppUsesNonExemptEncryption` as Boolean `false` in
[AppInfo.plist](App/AppInfo.plist). The app and extension rely on Apple’s HTTPS,
Keychain and file protection. CryptoKit hashes attachments to verify integrity.
Recheck [Apple’s export guidance](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations)
before adding cryptography or dependencies that change this assessment.

## App identity

The app and share extension appear as **Uplink**. Keep the KnowledgeHub scheme,
targets and bundle identifiers stable. Edit the light and dark layers in
[AppIcon.icon](App/KnowledgeHub/AppIcon.icon) with Icon Composer. Both targets
load the wordmark from [Brand.xcassets](App/Shared/Brand.xcassets).

## Changing the editor

Keep Markdown rules in the local package. Add tests there for new behavior.
The app and extension compile the same editor from `App/Shared`. Files in the
synchronized target folders join their targets automatically. The extension's
`Info.plist` is a build input and must stay out of Copy Bundle Resources.

Use Swift 6 with complete concurrency checking. The [formatter](.swift-format.json)
uses two spaces and a 100-character line length. [SwiftLint](.swiftlint.yml)
checks a focused set of correctness rules.

Check first use on a clean simulator. The only action should be **Connect to GitHub**.
Open setup and check that Privacy Policy and Support reach the published
Uplink pages. Repeat in connected Settings, Update token and demo Settings with
large text and VoiceOver. Confirm the token is masked after returning to the app.
Share a public link before setup and confirm Done dismisses without saving.
After setup test links and selected text with a comment. Check that normal and
queued captures have no copy action. Simulate a failed save, copy the Markdown
and verify the body and comment have one blank line between them. Closing the
extension should return to the host app. The automated bundle test checks
registration and versions without driving the share sheet.

Use synthetic data on a signed iPhone. Check the app switcher with an unsaved
draft, History, Settings, a revealed test token and the file or photo picker.
Switch apps, lock and unlock. Confirm the preview hides Uplink content, the
draft and upload state survive, and the token returns masked. Inspect the
sharing app separately. Uplink cannot cover another app’s window.

Share pages from Safari, another browser and two other apps, with and without
selected text. Record what arrives with each link. Edit the title, clear it and
check the note. A link shared alone should show no title field.

Edit a shared URL, remove private parameters in review and simulate a local
queue failure. Expect one actionable VoiceOver announcement and a selectable
cleaned source. Copy Markdown should paste only the visible text and comment,
including code indentation. Paste locally, check that Universal Clipboard does
not offer it on a second device, and verify expiry after two minutes. Repeat
with a new copy from another app before expiry. The newer item must survive.

Check Settings and attachment rows at default, largest standard and largest
accessibility text sizes in both appearances. Confirm clear space between
symbols and labels. See the [Settings](docs/images/settings-large-text.png) and
[attachment](docs/images/attachment-large-text.png) examples at the largest size.
At accessibility sizes hold each round toolbar control
to check its large content viewer and confirm its VoiceOver label.

Queue a large file from Share. In Uplink, verify that the upload count opens
History during the transfer and disappears after confirmation. Mix waiting and
paused captures and check the attention count takes priority. Test while typing
at accessibility text sizes. Keep Save visible and check that changing counts
preserves the caret. For a large in-app save, check the timing and resume advice.

Check a standalone web URL ending in an underscore or unmatched closing parenthesis
in both GitHub and a stock Obsidian vault. Compare its full link target with the
saved URL, including query and fragment. Repeat with an edited body and confirm
the original source remains in the YAML. Check that a two-line code sample
indented with a tab or four spaces renders as code in the body and comment.

## Pull Requests

Follow this workflow for each agent-authored PR unless the user explicitly
requests a different flow. Keep unrelated changes separate. Each PR needs its
own review and passing checks on its latest commit.

### Standard review

1. Record the scope, compatibility constraints and validation plan in the existing
   task or issue. Use Silta for registered work. If there is no task or issue,
   share the plan in chat.
2. Ask three independent subagents to review the same plan. Give each reviewer
   the relevant constraints and the brief below.
3. Reconcile their findings and update the plan before implementing.
4. Write meaningful tests before production changes whenever practical. For a bug
   fix, show that the regression test fails for the expected reason on the old
   code, then passes with the fix. Explain exceptions such as documentation-only
   changes. Avoid tests that just repeat the implementation or prose.
5. Have the same three reviewers examine the implementation against the updated
   plan. Resolve actionable findings, rerun affected checks and record each
   reviewer's conclusions and the disposition of their findings. If reviewers
   are unavailable, disclose the gap. Self-review cannot replace independent review.
6. Include the change, rationale, test results and documentation impact in the PR.
   For UI changes, add a screenshot or short recording when practical. Merge only
   after resolving actionable findings and confirming green CI on the current head.

| Reviewer | Review brief |
| --- | --- |
| Senior Architect | Check responsibilities, dependencies, data flow and concurrency across the core package, app and Share Extension. Flag compatibility risks. |
| Senior Tester | Check correctness, failure modes, edge cases and regression coverage. Distinguish what the package tests, simulator tests and manual checks actually prove. |
| Pragmatic Developer | Check that the change solves the stated need. Challenge unnecessary scope, abstractions and safeguards. Recommend the smallest sufficient solution. |

Every Pragmatic Developer review must use the [local YAGNI skill](.claude/skills/yagni/SKILL.md),
including plan reviews, implementation reviews and the exception below. For each
finding give the trigger, evidence, likelihood × impact score and recommendation.
The stopping rule ends optional rounds only. Required reviews, tests, CI and
unresolved blockers still apply.

### Small performance PRs

A single Pragmatic Developer may review the implementation without a separate
plan review only when **all** of these conditions hold.

- The PR is size S, solely improves performance and preserves behavior.
- Tests count the affected operations, and existing regression checks cover the change.
- The change preserves those checks, existing compatibility guarantees, persisted
  formats, capture behavior, privacy protections and share-sheet contracts.
- The task or issue already records the decisions, scope, compatibility constraints
  and validation budgets. No explicit requirement calls for additional reviewers
  or a separate plan review.

The reviewer checks behavior, operation counts, budgets and complexity using YAGNI.
The standard requirements for tests, resolved findings, recorded outcomes and
green CI on the current head still apply.

## GitHub capture integration

The app and share extension use the same SwiftUI editor for GitHub saves and
recovery-only Copy Markdown. Only the app manages repository setup.

- Use a separate, initialized private repository with a writable default branch.
  The public source repository is never a capture destination. Configure an expiring
  fine-grained token for only that private repository with Contents read and write.
  This permission covers the entire repository. An initial metadata check does
  not prove write access.
- Discover private repositories with the token before asking for a destination.
  Preselect only a single match. Connect rechecks the selection before storing
  the account. Switching repositories can reuse the saved token. Check that Back,
  dismissing the picker and replacing the token all require fresh discovery.
  After a failed confirmation with a new token, paste it again to retry.
- The app and extension sign with the same Keychain group in `App/Keychain.entitlements`.
  Both Info plists have to resolve to that same group. The account is device-only and
  available while unlocked. Disconnect removes it locally. Revoke the token on GitHub
  to invalidate it elsewhere.
- Register the App Group `group.dev.valtteriluoma.knowledgehub` for both targets
  on the signing team. Both use the same entitlements file. Local builds for a
  different team need their own registered group and matching container identifier.
- The app and extension enqueue the immutable payload before upload. A short lock
  protects atomic record changes. An expiring owner ID guards each upload. After a
  restart or lost acknowledgement, check the original file before any new create.
  The app uses continued processing on iOS 26 and finite background time on iOS 18.
  Keep redirect blocking and the per-request Keychain checks on the existing sessions.
  Each process sends one file at a time, because parallel writes to a branch
  conflict on GitHub. Text does not wait for that turn. The app and Share can
  still conflict with each other, so conflicts have to stay retryable.
  Share requests a coalesced app refresh for each live capture. The app requests one
  when it leaves the foreground with unfinished captures of up to 10 MB. Only
  the app registers the handler. It must honor leases and backoff, leave paused
  captures alone and leave unfinished work recoverable on expiration.
- The app rechecks repository ID, private visibility and default branch before writes.
  It cannot guard against changes made by the repository owner after the check.
  A note including metadata may use up to 1,000,000 UTF-8 bytes for inline verification.
- Automated network tests use synthetic responses. Transport tests run the production
  URLSession code with a session-local URLProtocol that intercepts every request.
  Never put a real token, private URL or private note in logs, test reports, commit
  messages or CI.

For device acceptance, sign both targets with the same team. On an iPhone with the
Mac off, share a public URL and selected text separately, add comments and verify one
file per capture under `inbox/`. Check the original URL after editing the body, compare
the bytes, try an offline save, and verify that disconnecting in the app removes
extension access. The hosted Keychain test runs in the app process only.
Share generated text and links just below, at and above 1,000,000 UTF-8 bytes.
Include multibyte characters and a large fallback title. Check extension memory
on the phone. Oversized input must show an error without queuing a partial note.
In both hosts use synthetic links only. Check a URL with an embedded username,
a signed query, an ordinary fragment and an edited source. Cancel the review,
then choose removal. Verify the preview, recovery copy, source metadata, Markdown
and offline retry all use the chosen version. Repeat with explicit original save.
In light and dark appearance, open Uplink through the system share sheet from
Photos, Files and a browser. Check loading, errors, composing with the keyboard
open and the final receipt. Expect a single sheet with no extra dimmed area
or decorative grabber. Also check History and Settings on the phone.
From Photos and Files, swipe down before editing, after adding and reverting
a comment, during a save and after completion. Repeat with the keyboard up and
down. Confirm edits and active saves block the swipe, Close still asks before
discarding, and only the unqueued draft disappears on dismissal. Confirm queued
payloads survive. Include the sensitive-link preview and a failed local save.

Queue a file offline, disconnect and relaunch. Check that History remains
reachable. Reconnect to a different repository and confirm no capture moves.
Reconnect to the original destination and verify eligible retries resume. Try
Keep and Discard on an unsent capture. Repeat after a refused write, a conflict and
an unconfirmed save, and confirm the stronger warning names the path to check.
Active uploads and conflict checks have no discard option. Remote files stay unchanged.

Rename the test repository with a capture queued, then rename its default branch.
Confirm each pause points to Change repository, and that choosing the repository
again delivers one copy to the new name and branch. Repeat with an unconfirmed note
after switching the default to another existing branch. Expect no second copy.

On a small display at accessibility text sizes, scroll through a long History,
Settings and the repository picker. Close or Back should stay visible at the
leading edge and come before the page content in VoiceOver. Repeat in Share
with the keyboard open, during private-link review and on the receipt.

Check that Close warns before losing edits, that updating the token starts masked
after Back, and that setup preserves a draft. With a slow connection, go back
during discovery and check that late results do not reopen the picker. Try an
interrupted save, verify its displayed path, and retry without creating a duplicate.

Save a link with and without a title, a photo, a file and a text. In History,
check that each row names its capture, wraps at accessibility text sizes and
keeps its title after saving and relaunching. VoiceOver should read the title,
type, status and time as one item. Upgrade from the App Store version with one
saved and one offline capture. Only the offline one should gain a title.

In History, confirm that saved and unsent captures show no path, and that touch
and hold and the VoiceOver action **Copy path** copy the note’s path. Where a
path is visible, check that its text can still be selected.
After a conflict, verify the original paths in the editor and History. Dismiss
the editor, relaunch and confirm that no automatic retry runs. Move the asset
aside but leave a conflicting note. **Check and retry** should write nothing.
Restore both matching files, recheck and confirm a saved receipt without a new
commit. Also test a missing note and a missing attachment separately.

With VoiceOver, confirm Settings initially describes a saved destination. Check
the connection online, offline and online again. Confirm each result is clear
without color and that switching destinations clears the previous result.
Complete discovery, connection, capture and retry with VoiceOver on an iPhone.
Check both Uplink and the share sheet. Listen for one result per attempt,
including a repeated failure, an inline validation error and a conflict.
Retry from History too. Confirm refreshes stay quiet and announcements omit
private content. Record signed-device results in #5.

Check recovery in the app and share extension with synthetic captures. For a
rejected token, confirm the app opens Update token and the share sheet offers
Done with instructions to return to Uplink. Check that offline, rate-limited,
missing-repository and deferred large-file receipts each explain the next step.
Before switching repositories, verify the pending count and original branches.
After switching to a different repository, the existing capture must keep the original
destination and path.

### Attachment acceptance on a signed iPhone

Use synthetic files and a disposable private repository. In New capture, type
a body and comment and use the paperclip. Try both Photos and Files, cancellation,
replacement, removal and malformed input. Check that text survives each step,
and that files over 1 MB can save directly from the app. Share one JPEG, PNG and
HEIC from Photos and a PDF from Files, each with and without a comment. Compare
the bytes with the representation the provider returned. Follow the Markdown link
from GitHub and Obsidian. Try the same filename twice and check for distinct paths.

Select three files in each picker and share them together from Files. Check that
a failed import leaves the old selection unchanged. Remove one file in the app,
review a sensitive link, then check the same reviewed text on both notes.
Try 10 files and an over-limit selection. Leave Uplink closed, tap Save to
GitHub in Share and wait for confirmation. Verify all notes and files on
GitHub. Repeat with Done during a transfer. Exercise the background refresh
and expiration handlers on a signed device. Check that retries verify existing
assets first. With Background App Refresh off, verify Share can still save
and that reopening Uplink recovers any unfinished work.
Under a slow connection, check that only one file uploads at once, that a text
note still saves meanwhile and that discarding a waiting file prevents its upload.
Compare bytes and check that each completed capture has one note and one asset.

On iOS 26, switch apps after queuing a batch. Check that the system Live Activity
shows progress without private details, then ends on completion. Save a text note
and one file under 3 MB and check that neither starts a Live Activity. Interrupt the
network briefly during a batch in the background and check that it still finishes.
Leave the network off and check whether the activity ends with **Open Uplink to finish**.
Queue text and a file offline in Uplink, leave the app, reconnect and check that a
background refresh can save them. Cancel a second run from the Live Activity and check History for recoverable work. Repeat with
the device locked, a network interruption, background expiration and iOS 18.
Verify reopening does not create duplicates or restart a completed activity.

With no account configured, share a 10 MB file and check that setup appears
without importing the file. Try a link with an image preview and confirm the URL
still appears. Check disconnected History in the app. After connecting, share the
file again and verify normal staging.

Test 999,999, 1,000,000 and 1,000,001 bytes, then 9,999,999, 10,000,000 and
10,000,001 bytes. Check extension memory at the cap and confirm a large file
can finish in the share sheet. During a slow queued upload, open Settings and return. Repeat with
Control Center and brief backgrounding. Check for one attachment upload, one
note and a saved receipt. Also check recovery after iOS suspends the app.
Interrupt a large upload on a slow connection and retry on Wi-Fi.
From Files and the share sheet, try JPEG renamed to .png, PNG renamed to .jpg
and HEIC renamed to .jpg. Verify the links use .jpg, .png and .heic respectively
and the bytes are unchanged. A nonempty .png containing unrecognized data
should save as an ordinary file. Uplink does not check for image corruption.
Confirm errors for an empty file, a folder, mixed text and files, and full storage.
Attach a CSV with a BOM, quotes and CRLF, a ZIP, a .txt file and an extensionless
file through Files and the share sheet. Verify exact bytes after offline recovery,
an ID-based path and the original filename as the link text. Open links to names
with brackets, `_`, `$` and `%%` in GitHub and Obsidian. Confirm selected text remains a
note and a web link with an image preview remains a link.
Queue offline, terminate, reopen and reconnect. Interrupt after each GitHub write.
Check that a retry reuses both paths, restores a missing file and stops on a
replacement. Verify the app leaves unresolved work intact when clearing History.

For large attachments, test the default 10 MB limit before enabling the toggle.
Use both app pickers at 10,000,001, 39,999,999, 40,000,000 and 40,000,001 bytes.
The share sheet must continue to reject files over 10 MB with instructions for
the app. Queue offline, disable the toggle, relaunch and confirm that the original
payload still uploads exactly once. Compare the downloaded bytes before opening
the note. Check a 10 MB upload at 2 Mb/s, a 40 MB upload spanning multiple lease
renewals, a lost response, low disk space, cancellation and foreground recovery.
Record device memory, storage and transfer time using synthetic data. Confirm
protected temporary upload files disappear on completion and cancellation.
