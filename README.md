<p align="center">
  <img src="website/public/icon.svg" width="88" height="88" alt="">
</p>

<h1 align="center">Uplink – Knowledge Capture</h1>

<p align="center">
  <strong>From the share sheet to your second brain.</strong><br>
  Save links, text and files from your iPhone as Markdown notes in a private GitHub repository.
</p>

<p align="center">
  <a href="https://apps.apple.com/app/uplink-knowledge-capture/id6850194492">App Store</a> ·
  <a href="https://valtteriluomapareto.github.io/uplink/">Website</a> ·
  <a href="https://valtteriluomapareto.github.io/uplink/setup/">Setup guide</a> ·
  <a href="https://valtteriluomapareto.github.io/uplink/support/">Support</a> ·
  <a href="https://valtteriluomapareto.github.io/uplink/privacy/">Privacy policy</a> ·
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

<p align="center">
  <img src="docs/images/first-use.png" width="23%" alt="Connect Uplink to GitHub">
  <img src="docs/images/new-capture.png" width="23%" alt="Write a note with a comment and check the private destination">
  <img src="docs/images/share-attachment.png" width="23%" alt="Save a PDF to GitHub from the share sheet">
  <img src="docs/images/history.png" width="23%" alt="Identify captures in History by their contents and upload status">
</p>

## What’s new in 1.1.0

- Select up to **10 files** in Uplink or the share sheet. Each gets its own
  [Markdown note](#markdown-notes) with your comment and a link to the file.
- [Uploads can continue in the background](#background-uploads) when you switch
  apps. On iOS 26 or later, a Live Activity can show progress.
- Edit the title or text shared with a link. Find captures in History by
  title, filename or first line.

## Try it

1. **[Download Uplink from the App Store](https://apps.apple.com/app/uplink-knowledge-capture/id6850194492)**
   on an iPhone running iOS 18 or later.
2. **Prepare a private repository** just for notes. It needs a writable default
   branch and a first commit. A README is enough.
3. **[Create an expiring fine-grained token](https://valtteriluomapareto.github.io/uplink/setup/)**
   for that repository alone. Set **Contents** to **Read and write**. This grants
   access to the **entire repository**, including files outside `inbox/`.
4. **Connect in Uplink.** Tap **Connect to GitHub**, paste the token and tap
   **Continue**. Check the repository and branch, then tap **Connect** and **Done**.
5. **Save a link.** In Safari, tap **Share → Uplink**. Look under **More** if
   needed. Add a comment and tap **Save to GitHub**. Once you see **Saved to GitHub**,
   open `inbox/` on the default branch to find the link and your comment together.

You can also type a note, paste a link or attach files in Uplink. The save
button stays above the keyboard. If the share sheet asks you to connect, finish
setup in Uplink and share the item again. Uplink checks for a destination
before importing a shared file. If the Keychain is locked, unlock your
iPhone and tap **Try again**.

### Try the local demo

With no repository connected, go to **Connect to GitHub → Setup help → Try demo**
and confirm **Start demo**. Leave the token field empty. Use sample content.
Both the app and share sheet show a demo label and save on this iPhone.
**History → View Markdown** shows the generated note. Paths illustrate where
the files would go in a repository. The demo never sends captures to GitHub.

In Settings, turn on **Simulate offline**, save a note, then turn it off and
close Settings to finish saving. Demo mode survives relaunch. Its large-file
switch lasts only for the current app run. **Settings → End demo** deletes
all demo captures and files, including queued items. Earlier GitHub captures
stay separate and demo notes cannot migrate to a live repository.

## Markdown notes

Uplink sends captures directly to GitHub. Each capture creates a Markdown
file on your default branch. A batch creates one capture per file.

- **Note** · `inbox/<id>.md` holds the body and your comment, separated by a
  blank line. The `source_url` field keeps the shared URL even if you edit the body.
- **Attachment** · `inbox/assets/<id>.<extension>` holds the original file.
  Uplink verifies it before creating the note with a relative link that shows
  the original filename. These are separate commits. If the note fails, the
  file can remain on GitHub.

If the sharing app supplies a page title or text with a link, the share sheet
shows it above the link. Edit or clear it before saving. Uplink never opens
the page to look for a title, so some links arrive without one.

Shared text and links over 1,000,000 UTF-8 bytes are rejected without truncation.
The final Markdown note must also fit within that limit, including the source,
metadata and comment.

<details>
<summary>Link formatting and attachment filenames</summary>

If a link fills the body or comment, Uplink wraps it in angle brackets so
Markdown keeps trailing characters like `_` and `)` in the link. To preserve
an indented code block, including URLs, start the field with four spaces or a tab.

The note links to a file by the name shown in the editor, or as **Open PDF** or
similar if there is no name. That name stays in Git history. Repository paths
use the capture ID instead.

For files labeled JPEG, PNG or HEIC, Uplink uses the image format it recognizes
for the link extension. Unrecognized images are saved as ordinary files and may
not open in an image viewer. Missing or unusual file extensions become `.bin`.
Some formats download when you follow the link.

</details>

## Private links

Uplink rejects standalone HTTP and HTTPS links that include a username or
password. If a link contains a common token, signature, access code or potentially
private fragment, Uplink previews the link with those details removed. Readable
section anchors such as `#browser_compatibility` pass without review. Long ones
with acronyms, dots, long words or several numbers may still ask.

Review both the edited text and the shared source. You can remove the details,
explicitly keep the original or cancel to keep editing. Removing details can
break a link. Keeping them can leave secrets in Git history. Offline retries
use the version you chose.

The check covers standalone links in the shared text, body and comment, the
shared source and exact copies of that source in prose. Review other text and files yourself.

## Photos and documents

Select up to **10 files** from Files or Photos using the paperclip in Uplink.
You can also select files in another app and tap **Share → Uplink**. Each file
gets its own Markdown note with the same text and comment. Uplink keeps the
bytes it receives, including metadata such as location. Removing or replacing
files in the editor keeps your text and comment.

| Where you start | Size per file | What to do |
| --- | --- | --- |
| Share sheet, one file or a batch | Up to 10 MB | Tap **Save to GitHub**. Keep the sheet open for immediate upload. |
| Uplink | Up to 10 MB | Tap **Save to GitHub**. |
| Uplink | Over 10 MB through 40 MB | Turn on **Settings → Allow large attachments**, then use the paperclip and **Save to GitHub**. |

Wait for the batch to be queued before leaving the editor. Uplink uploads
one file at a time. Check **History** for each result. If local storage
runs out while queuing, the editor keeps the remaining files for you to retry.

1 MB means 1,000,000 bytes. If another app shares only a filename, local URL
or plain text, use **Choose from Files** to attach the original.

### Large attachments

The 40 MB option is off by default. Turning it off leaves previously accepted
files available for upload and retry. The share sheet always has a 10 MB limit.

Each 40 MB upload needs about 53 MB of temporary space in addition to the
local file.
Uploading and verifying each 40 MB file transfers about 93 MB before retries.
Large files increase repository size, and repository rules may set a lower limit.

### Background uploads

**From Share**, Uplink starts uploading while the sheet is open. For a batch
or a file over 1 MB, you can tap **Done** once the files are queued on your
iPhone. This can interrupt the current attempt. If you need the files right
away, wait for **Saved to GitHub** in Share or open Uplink and check
**History**. Share does not start a Live Activity. In the local demo, open
Uplink to finish queued saves.

**From Uplink**, you can switch apps during an upload. On **iOS 26 or later**,
Uplink asks for extended background time for a batch of files or one file over
3 MB. When iOS grants it, a Live Activity shows progress and the number of
captures saved. It omits filenames, text and destination details. iOS decides
how large it appears. Text and one smaller file upload without it. Cancelling
the activity stops the current attempt. Unfinished captures stay on this iPhone
and can retry automatically. To stop retries, discard the capture from History.
The Live Activity removes discarded captures from its count.

On iOS 18, or when extended time is unavailable, iOS allows only a short time
to finish in the background. Keep your iPhone unlocked so Uplink can verify
files and read the Keychain. Locking your iPhone, force-quitting Uplink or
running out of background time can interrupt uploads. Unlock and reopen Uplink
to resume, then check History for **Saved**.

**Later**, a background refresh can send text and files up to 10 MB that are
still unfinished, without you opening Uplink. Captures take turns, so a slow
upload can’t use up every refresh. iOS chooses when to run the refresh and
may skip it. The phone must be unlocked and online. Larger files wait until
you open Uplink.

## Offline saves

Unsaved edits are temporary. Tap **Save to GitHub** and wait for confirmation
before closing.

**Queued on this iPhone** means Uplink has stored the note, any attachment
and the original destination locally. **Your iPhone may hold the only copy.**
Reopen Uplink while online and keep the phone unlocked until History shows
**Saved**.

In the share sheet, swipe down to dismiss an unchanged draft. After editing
or starting a save, use **Close** and confirm when prompted. **Done** closes
a queued capture without discarding it.

<details>
<summary>When uploads resume</summary>

Uplink retries temporary failures while active. Opening Settings or leaving
the app pauses new queue scans. Files already uploading can continue and retry
up to three times after short pauses, while iOS lets Uplink run. Going online
alone doesn’t guarantee a background refresh.

Reopening Uplink or closing Settings respects the next retry time. After a
GitHub rate limit, Uplink waits a minute before retrying. An interrupted
upload can take up to two minutes to become eligible again. Permission
failures pause uploads until you restore access.

</details>

## History and recovery

On **New capture**, tap the clock or the upload summary to open **History**.
The summary shows counts without note contents. History lists captures from
both the app and share sheet, newest first. Each row shows what you captured.

| Capture | First line | Second line |
| --- | --- | --- |
| Link | Title or shared text | Site name |
| Photo or file | Original filename | File type |
| Text | First line of the text | |

Titles stop at about 100 characters and shorten full web addresses to the site
name. A link without a title shows only its site. The status and original time
follow. Unsaved captures also show their repository and branch. Saved ones do
when the list has more than one destination. Captures saved before Uplink kept
titles show their status, time and destination.

The path appears when you may need to find or restore a file on GitHub. For any
other capture, touch and hold it and tap **Copy path**.

| What you see | What to do |
| --- | --- |
| **Couldn’t save** | Keep the editor open. Check the reason, available storage and connection. Tap **Try again** if offered. |
| **Queued** | Open Uplink while online and keep your iPhone unlocked. |
| **Upload paused** | Reconnect the original private repository, even if it has a new name or default branch. Retry from History. |
| **Save unconfirmed** | The note or attachment may already be on GitHub. Restore access and tap **Check and retry**. |
| **File conflict** | Automatic retries stop. Move the conflicting file aside on GitHub or restore its matching contents. Tap **Check and retry** in the editor or History. |
| **Saved** | GitHub confirmed the write or Uplink verified an exact match. To find the note on GitHub, touch and hold the capture and tap **Copy path**. |

**Retry** and **Check and retry** can upload a missing file from the local copy.
**Check and retry** checks the original paths first. For attachments, History
shows both paths if either file may already be there. Uplink never overwrites a different
file. If a conflict persists, retry manually after repairing the file.

During recovery, the editor may offer **Copy Markdown** for text and links.
It copies the visible text, link and comment without the extra link brackets.
Paste it on this iPhone within two minutes. If you edited the body, copy
the displayed source URL separately after pasting. Text you select and copy
yourself uses the normal system clipboard.

Uplink covers its window in the app switcher. When sharing from another
app, that app controls its own preview.

### Connection problems

If GitHub rejects the token, use **Settings → Update token**, then retry from
History. A 404 can also mean the token lacks access. Check the repository
and **Contents** permissions.

In Settings, **Saved destination** shows the repository configured on this iPhone.
Tap **Check connection** to verify its ID, private visibility and default branch
with GitHub. This check does not write a file or establish write access.

Switching to a different repository leaves pending captures with their original one.
Settings shows pending counts and destinations before you switch and warns if
it can’t read a record. Reconnecting to the original repository can resume
eligible uploads automatically.

If you rename the repository or its default branch on GitHub, saves pause until
you choose it again under **Settings → Change repository**. Pending captures then
follow the same repository to its new name and branch. If an earlier attempt may
have reached the old branch, Uplink checks there first to avoid a second copy.

### What stays on your iPhone

The app and share extension keep the token in the device-only Keychain and
pending captures in protected App Group storage excluded from backups. Once
GitHub confirms a save, Uplink replaces the local body and file with a receipt
containing the ID, time, destination and the lines that identify the capture in
History. These can include a page title, site name, filename or the first line
of shared or typed text. Receipts stay after you disconnect or change repository, until you
clear them. They use the same protected storage, excluded from backups.

- **Disconnect** removes the token from this iPhone and keeps pending captures.
  Revoke the token separately on GitHub. An in-flight request may finish.
  Uplink checks the destination and token before each follow-up request,
  including verification reads.
- **Discard from iPhone** stops retries and deletes one unsaved note and its
  local attachment after confirmation. If Uplink can’t rule out an upload, it
  warns that this may be your only copy and shows the path to check first.
  It’s unavailable during an active upload or conflict check.
- **Clear completed history** removes only local receipts for saved captures,
  including their titles.

None of these actions deletes files on GitHub. Deleting the app can remove
pending captures.

## Project layout

| Location | Responsibility |
| --- | --- |
| [KnowledgeHubCore](KnowledgeHubCore) | Swift package for captures, Markdown, uploads and platform-independent tests |
| [App/KnowledgeHub](App/KnowledgeHub) | SwiftUI app, repository setup, Settings and History |
| [App/KnowledgeHubShare](App/KnowledgeHubShare) | Share sheet input, presentation and completion |
| [App/Shared](App/Shared) | Shared editor, save session and Keychain integration |
| [App/KnowledgeHubTests](App/KnowledgeHubTests) | Hosted simulator tests for setup, capture and packaging |
| [website](website/README.md) | Astro website, local development and GitHub Pages deployment |

To run from source, open [App/KnowledgeHub.xcodeproj](App/KnowledgeHub.xcodeproj)
in Xcode and run the **KnowledgeHub** scheme on an iPhone simulator with iOS 18
or later. For a physical iPhone, see [signing and App Groups](CONTRIBUTING.md#github-capture-integration).

Run `scripts/verify.sh quick` for the core package or `scripts/verify.sh full`
for the app and extension. See [Contributing](CONTRIBUTING.md) for prerequisites,
signing and device checks.

## License

[MIT](LICENSE) © 2026 Valtteri Luoma
