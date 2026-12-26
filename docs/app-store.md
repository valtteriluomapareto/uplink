# Uplink for iPhone

## One-time setup

- In Xcode Cloud, edit the existing **TestFlight** workflow for Uplink.
  Check the repository and keep the `testflight-` tag prefix as its only
  automatic start condition. Choose **TestFlight and App Store** for Archive
  and add **Internal Testers** to the TestFlight post-action. A previous
  internal-only build cannot be promoted. Xcode Cloud handles signing.
- In GitHub, protect the `app-store` environment with a required reviewer and
  restrict deployments to the `main` branch. A solo maintainer must be able to
  approve their own run. Keep the App Store Connect team API key (App Manager)
  in environment secrets only. Use `ASC_KEY_ID`, `ASC_ISSUER_ID` and
  `ASC_KEY_CONTENT_BASE64` (the complete .p8 file encoded as one Base64 line).
  Keep the private key out of Git, workflow inputs, chat and logs. To rotate,
  pause draft runs, replace all three secrets together, verify access with the
  replacement and revoke the old key in App Store Connect. Revoke a suspected
  compromised key immediately.
- Confirm the existing app record uses `dev.valtteriluoma.knowledgehub`.
  If an initial iOS draft already exists, set its version to `1.0.0`.

## Release from GitHub Actions

Run each workflow manually on the current `main`. Ordinary merges run CI only.

1. **Bump Version** is optional. Skip it for 1.0.0 or a rebuild. For the next
   release, choose patch, minor or major. Open a PR using the run summary link.
   Add 1–4000 characters of release notes in
   `fastlane/release_notes/<version>/en-US.txt` before merging. Review the
   version, listing and screenshots together and wait for CI.
2. **Deploy to TestFlight** checks push CI and creates one tag per commit.
   Confirm that Xcode Cloud archived that commit. Install and test the build.
   Record the commit, marketing version and Xcode Cloud build number.
3. **Prepare App Store release** with a blank build number validates the files
   and runs offline tests without Apple credentials. To prepare the draft, run
   again with the exact tested build number. Before approving the environment,
   compare the tested archive’s source commit in Xcode Cloud with the workflow
   SHA and check the version and build number. The job checks current green
   `main` and Apple eligibility independently. It cannot verify the archive’s
   source commit. If the code changed, test a new candidate first.
4. Review the result in App Store Connect. Complete the private checks below,
   submit manually and decide when to release after approval.

The protected job creates or updates an editable iOS version with manual
release. It verifies the en-US version text and four iPhone screenshots before
attaching the processed, unexpired build. It never uploads a binary or submits
for review. Other locales, screenshot sizes and App Review details stay untouched.

For the first approved run, record the version, build, commit and workflow
link in the release issue. Inspect the resulting draft, repeat the same run
with approval and confirm the same four images, order, build and manual release
setting. Record the second link and any differences before submission.

If a run stops, inspect the draft. Earlier writes may have succeeded. Wait for
processing, resolve conflicting versions, unexpected filenames or stalled upload
placeholders manually, then retry with the same tested build. Completed images
are reused by checksum. Prior managed images are removed only after the four
reviewed replacements are present. Avoid concurrent edits during preparation.

## Validate the listing

Run the offline checks from the repository root with Ruby 3.3 and Bundler 4.0.9.

~~~sh
python3 -B scripts/version.py
python3 -B scripts/listing.py
(cd scripts && python3 -B -m unittest test_version test_listing test_release_actions)
BUNDLE_FROZEN=true bundle install
bundle exec ruby fastlane/test_prepare.rb
~~~

The en-US description, keywords, marketing URL and support URL live in
[fastlane/metadata/en-US](../fastlane/metadata/en-US). Keep review information
and account details out of that directory. The first release has no What’s New
field. Check [Apple’s listing limits](https://developer.apple.com/help/app-store-connect/reference/app-information/platform-version-information/)
before adding more fields.

Use the [Store graphics command](../CONTRIBUTING.md#app-store-graphics) on
a dedicated simulator to replace the four iPhone screenshots. Inspect every
image for private data, readable text and an accurate match to the candidate.
Copy only the approved, numbered PNGs to `screenshots/appstore/framed/en-US/`.
After inspecting them, record the exact files in order with the following command.

~~~sh
(cd screenshots/appstore/framed/en-US && shasum -a 256 *.png > ../../en-US.sha256)
python3 -B scripts/listing.py
~~~

The Mac compositor checks image decoding, dimensions and opacity. The portable
check compares the framed RGB PNGs to the reviewed checksums. Review image and
checksum changes together. These controls cannot judge the content of a screen.

## Public listing for review

Confirm the name and subtitle in App Store Connect before publication.
The proposed name is **Uplink – Knowledge Capture** and the subtitle is
**Save links, files and notes**. Keep the existing app record and bundle IDs.
Compare the [support page](https://valtteriluomapareto.github.io/uplink/support/)
and [privacy policy](https://valtteriluomapareto.github.io/uplink/privacy/) to
the shipped behavior and the App Privacy answers. The publisher approves any
change to the policy.

## Prepare reviewer access

[Guideline 2.1(a)](https://developer.apple.com/app-store/review/guidelines/#app-completeness)
requires prior Apple approval to substitute a built-in demo for an account due
to security obligations. Confirm that approval before relying on this route.
Explain that a GitHub token grants write access to an entire repository and
that the demo cannot exercise GitHub authentication, permissions or remote
commits. Ask Apple about additional evidence or access if required. Keep
credentials out of review notes, issue trackers, screenshots and logs.

### Suggested notes for App Review

Uplink saves Markdown files directly to a private GitHub repository. The local
demo uses the same capture editor, Markdown formatting, file import, share
extension and queue. A local inbox substitutes for GitHub, so the demo makes
no remote commits. No account or token is needed to try it.

1. With no repository connected, tap **Connect to GitHub**, leave the token
   field empty and expand **Setup help**. Tap **Try demo → Start demo**.
   The demo label appears in the app and share extension.
2. Enter `https://example.org/` and add the comment “Read again tomorrow”.
   Tap **Save to demo inbox**. Open **History** (clock) and tap **View Markdown**.
3. In Files, share a sample document with **Uplink**, using **More** if needed.
   Add a comment and save. For a 2 MB file, tap **Queue on iPhone** and open
   Uplink to finish the local save. Check the file link in **History → View Markdown**.
4. In Settings, enable **Simulate offline**. Close Settings, tap **New capture**
   if needed and save a short note. Check the queued entry in History. Disable
   **Simulate offline**, close Settings and check that the note becomes saved.
5. Choose **Settings → End demo → Delete and end demo** to erase the local
   demo inbox and return to setup.

### Maintainer checks

Test the walkthrough from a disconnected installation, including relaunch,
the system share sheet and deletion. Separately verify live saves in your own
private test repository. Check the signed archive and both target versions, privacy
manifests, export compliance and installation on an iPhone. The selected build
must be the exact tested **TestFlight and App Store** archive. Record its number
and source commit. An internal-only archive is ineligible. Check the final
listing, review access, contact details, availability, rights and age rating.
Select manual release. The maintainer submits for review and decides when to
publish after approval.
