<p align="center">
  <img src="Resources/LogoTile.png" width="112" alt="Gigaferry – fast Google Drive client for Mac">
</p>

<h1 align="center">Gigaferry — the fast Google Drive client for Mac</h1>

<p align="center">
  Made by <a href="https://brominestudio.com/">Bromine Studio</a> in Toronto. <a href="https://brominestudio.com/products/gigaferry">About the app</a><br>
  由多伦多的 <a href="https://brominestudio.com/zh">Bromine Studio</a> 开发。<a href="https://brominestudio.com/zh/products/gigaferry">中文介绍</a>
</p>

<p align="center">
  <b>Upload and download Google Drive at full broadband speed. Browse it like Finder. Free and open source.</b><br>
  Multi-threaded Google Drive uploader &amp; downloader · Finder-style Drive browser · SD card / SSD backup · native macOS app powered by <a href="https://rclone.org">rclone</a>
</p>

<p align="center">
  <a href="https://github.com/brendanc321/Gigaferry/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/brendanc321/Gigaferry?label=release&color=2ee3cc"></a>
  <a href="https://github.com/brendanc321/Gigaferry/releases"><img alt="Downloads" src="https://img.shields.io/github/downloads/brendanc321/Gigaferry/total?color=2ee3cc"></a>
  <img alt="macOS 13+ on Apple Silicon" src="https://img.shields.io/badge/macOS-13%2B%20%C2%B7%20Apple%20Silicon-black?logo=apple">
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-blue"></a>
  <a href="https://rclone.org"><img alt="Powered by rclone" src="https://img.shields.io/badge/powered%20by-rclone-3f79ad"></a>
  <a href="https://github.com/brendanc321/Gigaferry/stargazers"><img alt="GitHub stars" src="https://img.shields.io/github/stars/brendanc321/Gigaferry?style=social"></a>
</p>

<p align="center">
  <a href="https://github.com/brendanc321/Gigaferry/releases/latest"><b>⬇︎ Download Gigaferry for Mac (free)</b></a>
  &nbsp;·&nbsp; macOS 13+ · Apple Silicon · MIT License
  &nbsp;·&nbsp; <a href="https://brendanc321.github.io/cloudferry-site/">Website</a>
  &nbsp;·&nbsp; <a href="#getting-started">Getting started</a>
</p>

<p align="center">
  <img src="docs/screenshots/transfers-dark.png" width="880" alt="Gigaferry uploading to Google Drive at full speed with a live throughput monitor">
</p>

> **New in 1.8: huge files pick up where they stopped.** Uploads to and downloads from Google Drive of files of 1 GB or more now continue from the last saved byte after a dropped connection, a crash or a restart, instead of starting over. And **Speed & network** shows your transfers live, as streams of sand flowing between Google Drive, your router and your Mac. [Release notes](https://github.com/brendanc321/Gigaferry/releases/latest).

---

### Google Drive on a Mac shouldn't feel like this
- 🐢 **"I pay for 1–2 Gbps. Why do my uploads crawl at a few hundred Mbps?"**
  - The Google Drive website and app move only a handful of files at a time, and each file waits for its own start-up and confirmation, so your fast line and fast Mac sit idle between files.
  - With **thousands of photos** it's worse: the speed graph bounces up and down like a heartbeat.
  - Gigaferry keeps dozens of files in flight and checks them in parallel, so your connection stays full.
- 💾 **"Google Drive for desktop is eating my Mac."**
  - The official app keeps a local cache that often shows up as tens or hundreds of GB of mysterious **"System Data"** in Storage settings.
  - Gigaferry stores nothing: no sync, no cache, files stream straight to and from the cloud.
- 🧩 **"My download came as 12 zip files."** Drag the folder to Finder instead. It arrives as a folder, at full speed.
- 🖱 **"Managing files in a browser tab is painful."** You get a Finder-style window with thumbnails, Quick Look, folder sizes and drag & drop.
- 🗂 **"Which shoot was `EOS_DIGITAL_3` again?"** Gigaferry asks for the shoot date, project and camera as you plug a card in, and files it under a name you'll recognise next year.
- 😵 **"Did everything actually upload? Can I format this card?"** Every file is checked. **"Safe to format"** only appears when the whole card was backed up and the check passed.

**Gigaferry fixes all of it, and lets you use Google Drive the way you use Finder.** ⚡ [Run the live speed check](https://brendanc321.github.io/cloudferry-site/#speedcheck) to see what parallel transfers can do on your connection.

**Gigaferry is a free, open-source Google Drive client for macOS that's built for speed.** It moves files to and from Google Drive with **up to 32 parallel transfers** and **multi-threaded downloads**, so it can **max out a gigabit (or faster) home connection**. There's no syncing and no local cache, and connecting Google Drive needs no Terminal.

On top of that you get:
- a **Finder-style Google Drive browser** with photo and video thumbnails, Quick Look, video streaming and folder sizes;
- **Shared with me** and **link sharing** built in;
- a **camera-card import window** that names each backup by shoot date, project and camera, and lets you back up the whole card or just the clips you pick;
- a "set it and forget it" **backup queue** for SD cards, SSDs and huge folders that checks every file when it's done.

Under the hood Gigaferry drives [rclone](https://rclone.org), the battle-tested open-source engine for cloud storage. So it also works with **Dropbox, OneDrive, Amazon S3, Backblaze B2, Cloudflare R2, SFTP and 70+ other clouds**, all through a native Mac interface.

## Getting started

<a id="install"></a>

### 1. Install

1. Download **`Gigaferry-x.y.z-arm64.dmg`** from the [latest release](https://github.com/brendanc321/Gigaferry/releases/latest).
2. Open it and drag **Gigaferry** into **Applications**. (If you open Gigaferry straight from the disk image instead, it offers to move itself into Applications.)
3. **First launch.** Gigaferry is free and open source, but it isn't notarized by Apple (that requires a paid developer account), so macOS blocks it the first time:
   - Open Gigaferry once. When macOS says it can't verify the app, click **Done**.
   - Go to **System Settings → Privacy & Security**, scroll down to *"Gigaferry was blocked…"*, click **Open Anyway** and confirm.
   - *Or* run once in Terminal:
     ```bash
     xattr -dr com.apple.quarantine /Applications/Gigaferry.app
     ```

**Requirements:** macOS 13 Ventura or later on Apple Silicon (M1 or newer). rclone is built in, so there's nothing else to install.

### 2. Connect Google Drive (first-run setup)

The first time Gigaferry opens, it asks for your **language** (your Mac's language is marked *Recommended*) and shows a **six-card tour** of what it can do. Then a short setup walks you through connecting: **choose how to connect → sign in to Google in your browser → pick the backup folder → ready.** Gigaferry only says "connected" after a real test passes, and it shows which Google account it connected to. You can reopen the setup any time from **Gigaferry → Set Up Google Drive…**.

There are two ways to connect. Either way your files go to **your own** Google Drive.

|  | **Quick start** | **Your own Google key** |
|---|---|---|
| Setup | About 1 minute: just sign in in your browser | About 5 minutes, once, free: an in-app checklist walks you through Google Cloud |
| How it works | Uses rclone's built-in key, which is shared by every rclone user | Uses a key under your own Google account that only you use |
| Speed & reliability | Google throttles the shared key, and could switch it off at any time | No throttling shared with other apps; thumbnails and sharing work best |
| Choose it when | You want to try Gigaferry, or move a few files today | You back up cards regularly, move hundreds of GB, or keep seeing rate-limit errors |

You can start with Quick start and switch later from **Remotes → Use my own key…**. Your files, queue and history stay as they are. Step by step: **[Set up your own Google key](docs/setup-google.md)**.

### 3. Back up a card or folder

- **Camera card:** plug it in. The **Back up cards** window asks for the shoot date (read from the clips), the project and the camera, and shows exactly which folder each card will go to. Click **Start backup** and walk away.
- **Anything else:** drag folders or files onto the window, the Dock icon, or any folder in **Browse**.
- Format a card only once it says **Verified · safe to format**.

### 4. Browse and download

Open **Browse** to see your Drive like Finder. Drag files or folders to Finder to download them, or right-click → *Download to…*. To go faster, pick a preset in **Settings** or run the speed test on the **Speed & network** page.

More detail: **[Getting started guide](docs/getting-started.md)** · **[Troubleshooting](#troubleshooting)**

## Why Gigaferry?

- 🚀 **Full-speed transfers.**
  - Up to 32 files move at once, and big downloads are split into parallel streams.
  - Upload chunk sizes and buffers are tuned for Google Drive.
  - A built-in speed test measures your real line and recommends the best settings.
- 💾 **No sync, no cache, no wasted disk space.** Files stream directly between your disk and Google Drive. Back up a 1 TB card from a laptop with 50 GB free.
- 🎬 **Card backups that make sense.**
  - Folders named by shoot date, project and camera, with the card's own structure kept inside.
  - A second card from the same camera goes into `Card 2`, never on top of the first.
  - Back up the whole card, or just the clips you choose.
- 🗂 **A real file manager for Google Drive:**
  - icon or list view with thumbnails;
  - Space-bar Quick Look and video streaming;
  - drag & drop to upload, download or move;
  - folder sizes worked out for you, rename, new folder, Trash.
- 👥 **Several Google accounts and Shared drives.** Personal and work accounts side by side, each with My Drive, its Shared drives and Shared with me. Back up straight into a company Shared drive.
- 🧹 **Organize your Drive.** One scan finds duplicates, the biggest files, `.DS_Store`-style junk and empty folders, sorts loose photos into date folders and batch-renames. Nothing is deleted outright: it all goes to the Drive Trash first.
- 🖼 **A real photo & video viewer.** Zoom to the original, filmstrip, camera and lens info; J/K/L, frame-by-frame, in/out points, clip export and frame grabs, streamed straight from Drive.
- 🤝 **Sharing built in:**
  - Shared with me;
  - open any Google Drive link a friend sends you;
  - share by link or email, and see and remove who has access.
- 🌙 **Set it and forget it.**
  - Queue several drives and leave it overnight. Gigaferry handles Google's 750 GB/day upload cap by itself: it pauses uploads to that account, then picks up again on its own.
  - Pull a card out by mistake and the task waits for that exact card. Plug it back in and it continues without re-sending finished files.
  - It retries network errors, resumes after a crash or reboot, and **checks every file** when it's done.
  - A 300 GB clip that stops at 299 GB **continues from there**; it doesn't start over.
- 🔒 **Private by design.** There are no servers, no accounts and no telemetry. Your Google sign-in never leaves your Mac.
- ✨ **Native and beautiful.**
  - Swift + AppKit, menu bar panel and Dock progress;
  - a floating glass sidebar on macOS 26;
  - Light, Dark and **Liquid Glass** themes;
  - in 9 languages, from English and 中文 to 日本語, 한국어, Español, Français, Deutsch and Português.

## Who is it for?

Anyone who moves **a lot of data** in or out of Google Drive:
- **Photographers & filmmakers:** back up memory cards and SSDs straight to Drive, named by shoot and camera, with a "safe to format" check.
- **Video editors, music producers, 3D artists:** upload project folders and multi-gigabyte renders without babysitting a browser tab.
- **Anyone downloading big shared folders:** clients, collaborators or friends sending you a Drive link. Grab the whole folder at full speed.
- **Families & home users:** get years of photo libraries off old drives and into the cloud.
- **Researchers, IT & power users:** migrate datasets, archives and whole drives, or get a GUI for rclone on macOS.

## Features

### Speed & transfers
- **Multi-threaded Google Drive uploads and downloads:**
  - up to 32 parallel file transfers;
  - parallel streams for large downloads;
  - tunable chunk size, buffers and API request rate.
- **Huge files continue where they stopped (new in 1.8):** files of 1 GB or more going to or coming from Google Drive resume from the last saved byte after a network drop, a crash, a restart or a pulled card. Google is asked what it already has and only the rest is sent; the finished file is compared with Google Drive's checksum. Change the size (1, 4 or 16 GB) or turn it off in **Settings → Geek → Reliability**.
- **One-click presets:** Balanced, *many small files* (photo cards), *single huge file* (video), *overnight multi-drive*. You can give a single queued task its own preset from its right-click menu.
- **Speed test** against your real cloud, with recommended settings.
- **Live speed limit (new in 1.4):** a **Speed** menu in the Transfers header and the menu bar: Full speed, 50, 20 or 5 MB/s, *Pause for 1 hour* or *Pause until 23:00*. It applies right away to running transfers, a "Limited to 20 MB/s" chip shows where the speed is displayed, and it's remembered after a restart.
- **Bandwidth schedule** (e.g. slow during the day, full speed at night).
- **Skips system junk** (`.DS_Store`, `.Spotlight-V100`, `._*` …) and supports custom filters.

### Camera cards (new in 1.4)
- **Name the shoot, not the card.** Insert a card (or drop it on the window) and the **Back up cards** window asks for:
  - the **shoot date**, read from the clips' recording date (it tells you when footage spans several days);
  - the **project** and an optional **sub-shoot**;
  - a **camera** name for each card ("Cam A"), with a *Same as last card* shortcut.
- A live preview shows exactly where each card goes, for example `2026.11.25 Brand Film/Day 2/Cam A/`, with the card's own structure (`PRIVATE/M4ROOT/CLIP`, `DCIM` …) kept inside.
- **No mix-ups:**
  - a second card from the same camera goes into `Cam A/Card 2`, never into the first card's folder;
  - a camera folder already in Drive that Gigaferry doesn't know about is compared with the card first, and goes to `Card 2` if the files differ;
  - if an upload would replace a different file that's already in Drive, the old copy is moved to `_Gigaferry-replaced` instead of being lost.
- **Your layout, your way:** pick a layout in **Settings → Card backups** (*Date Project / Shoot / Camera*, *Project / Date Shoot / Camera*, or **Classic: CardName_date**, the 1.3 behaviour), or edit the template with `{date}` `{project}` `{shoot}` `{camera}` `{card}`. Three date formats.
- **Remembers cards and cameras.** Re-insert a card and the window fills itself in. The same card goes back to its own folder and only uploads what's new.
- **Back up part of a card.** Click **Choose…** to pick clips by type (Video, RAW, Photos, Audio, Proxies), by shooting day, or by folder:
  - sidecar files (XML, thumbnails, XMP) and the card's index files always come along;
  - many multi-file recordings (Panasonic P2, GoPro chapters, RED, CinemaDNG sequences …) stay together as one choice;
  - partial backups are marked **Partly backed up** and never say "safe to format".
- Recognises Sony, Canon, Panasonic (incl. P2), AVCHD, RED, Blackmagic and any `DCIM` card. Disk images, network shares and Time Machine disks aren't offered for backup.
- **Eject** cards from Gigaferry, optionally automatically once they're verified, and mute a drive with *Never offer for this drive*.

<p align="center">
  <img src="docs/screenshots/card-import-dark.png" width="640" alt="Gigaferry Back up cards window: shoot date, project and camera per card, with a second Cam A card filed under Card 2">
</p>

### Google Drive browser (Finder-style)
- **Thumbnails** for photos and videos (with video duration), in icon or list view, with adjustable size.
- **Quick Look** (Space): view images and **stream videos without downloading**; scrubbing works. Camera formats that can't play in the app (MXF, BRAW, R3D …) show a poster, the file's details, and Download / Open in Google Drive buttons.
- **Folder sizes, automatically (new in 1.4):**
  - worked out in the background when you open a folder, and remembered after a restart;
  - shown with their age ("≈ 3 h ago") and refreshed quietly;
  - while a backup is running, sizing waits so it doesn't slow the upload (*Calculate now* if you need a number);
  - switch it off with *Calculate folder sizes automatically* in the "…" menu.
- **Drag & drop:**
  - drop from Finder to **upload**;
  - drag to Finder to **download**;
  - drop onto a folder, a breadcrumb or a sidebar place to **move** (hold the drag to spring it open).
- **Move to… (new in 1.6):** right-click → *Move to…* opens a folder tree already unfolded to where you are, so moving something out of a deep folder is one click. Recent destinations are one-click buttons, and folders you can't use (the one you're in, or a folder inside itself) are greyed out with the reason.
- **Nothing gets replaced silently (new in 1.6):** when a move, drag included, meets an item with the same name you choose **Keep Both** (the moved one becomes `clip 2.mp4`), **Replace** (the old one goes to the Google Drive Trash) or **Skip**.
- **Undo moves with ⌘Z (new in 1.6):** moves within one account undo and redo (⇧⌘Z) from the Edit menu, names included.
- Files dropped onto a folder you picked land **right in that folder**, never under a drive-name or disk-path subfolder (new in 1.6).
- Your selection stays put through refreshes, re-sorting and view switches. The delete prompt names what will be deleted and how big it is.
- Right-click any folder → **Use as backup destination**. **Recent backups** in the sidebar jump to where your last backups went.
- Rename, new folder, Get Info, copy path, open in Google Drive on the web, move to Drive Trash.
- Back / forward, clickable path bar, search, sort, keyboard shortcuts (⌘[ ⌘] ⌘↑ ⌘I ⇧⌘N ⌘⌫).

### Several Google accounts & Shared drives (new in 1.5)
- **One sidebar, every account.** Browse groups each Google account under its email or a nickname you choose (*Rename display name…*), with **My Drive**, its **Shared drives** and **Shared with me**. Other clouds are listed below.
- **Add Google account…** connects another account (for example your company's Google Workspace) next to the first. It can reuse your own Google key, and it never changes your backup destination on its own.
- **Shared drives everywhere:** browse, upload, share and preview inside them, and pick one as the destination for card backups, new transfers or the default backup folder. The 750 GB/day limit is still tracked per account.
- **Safe moves between accounts:** dragging between two accounts (or between My Drive and a Shared drive) asks first and copies through the queue, because Google can't move files across accounts.

<p align="center">
  <img src="docs/screenshots/browse-accounts-dark.png" width="880" alt="Gigaferry Browse sidebar with two Google accounts, each with My Drive, Shared drives and Shared with me">
</p>

### Organize your Google Drive (new in 1.5)
- **One scan, many answers.** Scan a whole drive, a Shared drive or one folder. Gigaferry only reads the file list (names, sizes, checksums); nothing is downloaded or changed.
- **Storage overview:** account storage and trash, what kind of files take the space (video, photos, documents…) and the largest folders.
- **Duplicates:** identical files found by checksum, grouped, with the space you'd get back. Keep the oldest, the newest or the one with the shortest path, then move the rest to the Trash.
- **Large files, junk files (`.DS_Store`, `._*`, `Thumbs.db`…), empty folders:** review, then move to the Trash in one go.
- **Sort by date:** move loose photos and videos into date folders (`2026.12.05`, `2026-12-05` or `2026/12`), using the photo's capture time when Drive has it.
- **Batch rename** (also from Browse: select several items → *Rename N items…*): find & replace, prefix / suffix, numbering, dates, with a live preview. It never overwrites a file.
- **Drive Trash:** see how much it uses, open it in the browser, or empty it (asks twice; this is the only permanent step).
- Everything is re-checked right before it runs, skips files a transfer is using, and shows up in the logs.

<p align="center">
  <img src="docs/screenshots/organize-dark.png" width="760" alt="Gigaferry Organize page: storage overview, duplicates, large files, junk files and empty folders in Google Drive">
</p>

### Photo & video viewer (new in 1.5)
- **Photos:** opens instantly from Drive's preview, then zoom (pinch, ⌘+ / ⌘−, double-click for 100%) and the original loads when you need the detail. Filmstrip of the folder, slideshow, rotate, full screen, and **star** files in Drive.
- **Info panel (I):** size, dimensions, capture date, camera, lens, focal length, aperture, shutter, ISO and location; for videos: duration, resolution, frame rate, codec and bitrate.
- **Video:** streams from Drive with scrubbing. **J / K / L** shuttle (2×, 4×), **← / →** one frame at a time, **I / O** to mark a range, **⌘E** to export just that clip, **⌘S** to save the current frame as a JPEG, playback speed, loop and timecode. Press **?** for every shortcut.
- *Show only photos & videos* in Browse's "…" menu hides everything else.

<p align="center">
  <img src="docs/screenshots/viewer-photo-dark.png" width="430" alt="Gigaferry photo viewer with EXIF info panel and filmstrip">
  &nbsp;
  <img src="docs/screenshots/viewer-video-dark.png" width="430" alt="Gigaferry video viewer with timecode, in and out points, frame grab and clip export">
</p>

### Sharing
- **Shared with me:** browse, preview and download files others shared with you, and **upload into shared folders** you can edit.
- **Open a Google Drive link:** paste a folder link to browse it, or a file link to download it.
- **Share files and folders:**
  - "Anyone with the link" (viewer or editor), or invite people by email (viewer / commenter / editor);
  - see who has access, remove them, copy the link.

### Backup & safety
- **Drop a drive, it's on its way:** drag cards, folders or files onto the window or the Dock icon, or right-click them in Finder → **Services → Upload with Gigaferry** (new in 1.5). Camera cards open the **Back up cards** window; other drives, folders and files are added to the queue.
- **A "safe to format" you can trust (new in 1.4).** It only appears when the **whole card** was backed up and the **latest check passed**. A failed check is always shown, and partial backups never get the badge. Records from older versions that had a failed check are corrected on first launch.
- **Checks that don't get lost.** Every upload is checked against Drive (file list and sizes; a full hash compare is available too). Checks run one at a time in the background, with progress and Cancel, and pick up again after a relaunch. If the card isn't plugged in, the task says **Insert card to verify** and checks by itself when the card is back.
- **Cards are recognised by identity, not by name (new in 1.4).** Pull a card mid-upload and the task waits for it ("Insert card 'Untitled' (64 GB)…"). Re-insert it, even at a different mount point, and it continues without re-sending finished files. A different card with the same name is never uploaded by mistake.
- **Errors in plain language, each with one fix button (new in 1.4):**
  - macOS blocked access → **Open Privacy Settings**;
  - a card that can't be read → "Do NOT format";
  - offline → continues when the network is back;
  - Drive full → the queue pauses, with **Open Drive Trash** and **Resume**;
  - some files failed → **Retry just the failed files**;
  - a read-only shared folder or a missing destination, explained;
  - the raw error is one click away under **Details** / **Copy details**.
- **Where uploads go & naming (new in 1.6):** in Settings, choose whether drops into a folder you picked go *right into that folder* or *into a dated subfolder*; whether quick backups go *right into the backup folder*, into *a folder for each day* or into *a "DriveName_date" folder per drive* (optionally keeping the drive's folders); and what happens when the cloud already has a file with the same name: **move the old one aside** into `_Gigaferry-replaced` (default), keep both, replace it or skip. A live preview shows the resulting path. Card backups always keep the old copy.
- **Google Drive's 750 GB/day limit** is detected and handled automatically, per account. Downloads keep going while uploads wait.
- **Auto-retry** (2 / 10 / 30 min), single-task pause, drag-to-reorder queue, resume after crash, keeps the Mac awake. Pause, cancel and remove never trip over a transfer that's just starting.

### Monitoring
- **Live monitor:**
  - speed in MB/s and Mbps, with an LED throughput meter (1 / 5 min);
  - average, peak, active connections, ETA and an **"all done ≈ 15:36"** forecast, plus "starts ≈" on each waiting task;
  - the speed and ETA drop to idle the moment nothing is transferring, so they never freeze on the last number.
- **Speed & network (new in 1.8):** a live map of where your data is going, drawn by the graphics chip at your display's own refresh rate. Each transfer is a stream of sand: the faster it is, the denser and quicker the sand. Point at anything for the numbers. The speed test is on the same page.
- **"All done" summary (new in 1.4):** when the queue finishes you get one card with how much moved, how long it took, average and peak speed, which cards are verified and safe to format, and anything that needs attention (with **Retry failed**). One notification for the whole queue, not one per task.
- **Tidy queue:** *Retry failed (N)*, *Clear finished* (keeps failed tasks unless you say otherwise), and shortcuts ⌥⌘P (pause all), ⇧⌘R (retry failed), ⌘⌫ (clear finished).
- **Per-file view:** every file in flight with progress and speed, plus recently finished files including failures.
- **Menu bar panel**, **Dock badge** and notifications. Sizes are shown like Finder does (750 GB = 750,000,000,000 bytes).
- **History** of every transfer, with shoot details and check results (CSV export), and readable **logs**.

<p align="center">
  <img src="docs/screenshots/speed-network-dark.png" width="640" alt="Gigaferry Speed &amp; network: an upload and a download drawn as streams of sand between Google Drive, the router and the Mac">
</p>

### Clouds & accounts
- **Google Drive:**
  - a **first-run setup** with Quick start or your own Google key (see [Getting started](#getting-started));
  - a **6-step checklist for your own Google key**: each Google Cloud step has a button that opens the right page, and the downloaded `client_secret_….json` is picked up from Downloads automatically;
  - sign-in errors explained in plain words, each with a fix;
  - safe switching: a new sign-in goes to a temporary connection and only replaces the old one after a test passes. **Re-authorize…** keeps your own key and never quietly falls back to the shared one;
  - the connected Google account is shown on each Drive;
  - **several accounts and their Shared drives** at once (see above).
- **Any rclone remote:** Dropbox, OneDrive, S3, B2, R2, SFTP, WebDAV, pCloud, Box and more, via **Remotes → Add a cloud**. Cloud-to-cloud copies are supported too.

### App & updates (new in 1.4)
- **Check for Updates…** (Gigaferry menu, menu bar, ⌘K) sends one anonymous request to GitHub and shows the release notes. **Download** opens the release page; Gigaferry never downloads or installs anything by itself. An optional weekly check is off by default, and you can skip a version.
- **Move to Applications:** opened straight from the disk image, Gigaferry offers once to move itself into Applications. An older copy goes to the Trash (so you can put it back), and the disk image can be ejected for you.
- **Help / About** has a Getting started list, a Troubleshooting list with fix buttons, **Copy diagnostics** and **Report a problem**.
- **9 languages (new in 1.6):** English, Simplified Chinese, Traditional Chinese, Japanese, Korean, Spanish, French, German and Brazilian Portuguese. Pick one on first launch or any time in **Settings → Language** (it switches instantly, no restart), or choose *Follow Mac*.
- **Simple / Geek (new in 1.6):** Settings opens in Simple mode with the everyday options; Geek mode shows every transfer knob. If you already changed advanced settings, Geek mode is kept for you.
- **Show Tutorial…** in the Help menu, the Help page and ⌘K replays the welcome tour.

<p align="center">
  <img src="docs/screenshots/browse-dark.png" width="880" alt="Google Drive browser for Mac with photo thumbnails, Finder-style">
</p>

<p align="center">
  <img src="docs/screenshots/transfers-light.png" width="430" alt="Gigaferry light theme">
  &nbsp;
  <img src="docs/screenshots/menubar.png" width="300" alt="Gigaferry menu bar upload progress">
</p>

## How does it compare?

|  | **Gigaferry** | Google Drive for desktop | drive.google.com in a browser | rclone (command line) |
|---|:---:|:---:|:---:|:---:|
| Uploads straight from a card / SSD without copying to your Mac first | ✅ | ❌ (uses a local cache) | ✅ | ✅ |
| Tunable parallel transfers (up to 32) and multi-threaded downloads | ✅ | ❌ | ❌ | ✅ |
| Upload queue that survives restarts and handles the 750 GB/day cap | ✅ | ⚠️ | ❌ | ⚠️ (flags / scripts) |
| Verifies every file after upload | ✅ | ❌ | ❌ | ✅ (`rclone check`) |
| Names card backups by shoot date, project and camera | ✅ | ❌ | ❌ | ⚠️ (scripts) |
| Thumbnails, Quick Look and video streaming | ✅ | ✅ (via Finder) | ✅ | ❌ |
| Shared with me, open links, manage sharing | ✅ | ⚠️ | ✅ | ⚠️ |
| Several Google accounts and Shared drives side by side | ✅ | ✅ | ⚠️ (one account per tab) | ✅ |
| Finds duplicates, big files, junk and empty folders, then trashes them safely | ✅ | ❌ | ⚠️ (storage page lists big files) | ⚠️ (`rclone dedupe`) |
| Photo zoom with EXIF info, video J/K/L, frame grabs and clip export | ✅ | ⚠️ (via Quick Look) | ⚠️ (basic preview) | ❌ |
| Available in 9 languages | ✅ | ✅ | ✅ | ❌ (English) |
| Works with 70+ other clouds | ✅ | ❌ | ❌ | ✅ |
| No Terminal needed for Google Drive | ✅ | ✅ | ✅ | ❌ |
| Free & open source | ✅ (MIT) | Free | Free | ✅ (MIT) |

*Real-world speed depends on your connection, your disk and Google's limits. Google Drive uploads each single file over one connection; parallelism comes from moving many files at once and from parallel streams on downloads.*

## Guides

- [A Google Drive for desktop alternative for Mac (no sync, no cache)](https://brendanc321.github.io/cloudferry-site/google-drive-for-desktop-alternative-mac.html)
- [Upload large files to Google Drive faster on a Mac](https://brendanc321.github.io/cloudferry-site/upload-large-files-google-drive-fast-mac.html)
- [Download a Google Drive folder without zip files](https://brendanc321.github.io/cloudferry-site/download-google-drive-folder-without-zip.html)
- [Google Drive's 750 GB daily upload limit, explained](https://brendanc321.github.io/cloudferry-site/google-drive-750gb-upload-limit.html)
- [Remove .DS_Store and ._ files from Google Drive](https://brendanc321.github.io/cloudferry-site/remove-ds-store-files-google-drive.html)
- [Back up an SD card to Google Drive on a Mac](https://brendanc321.github.io/cloudferry-site/backup-sd-card-to-google-drive-mac.html)
- [Preview Google Drive videos without downloading](https://brendanc321.github.io/cloudferry-site/preview-google-drive-videos-mac.html)
- [Find and delete duplicate files in Google Drive](https://brendanc321.github.io/cloudferry-site/google-drive-duplicate-finder.html)
- [Use multiple Google Drive accounts and Shared drives on a Mac](https://brendanc321.github.io/cloudferry-site/multiple-google-drive-accounts-mac.html)
- [An rclone GUI for Mac](https://brendanc321.github.io/cloudferry-site/rclone-gui-mac.html)
- [Connect Gigaferry to Google Drive (setup guide)](https://brendanc321.github.io/cloudferry-site/setup-google.html) · [中文简介](https://brendanc321.github.io/cloudferry-site/zh/)

## Troubleshooting

**macOS says it can't verify Gigaferry / "Gigaferry was blocked".** Gigaferry is free and open source, but it isn't notarized by Apple (that requires a paid developer account), so macOS blocks it the first time:
- Open Gigaferry once. When macOS says it can't verify the app, click **Done**.
- Go to **System Settings → Privacy & Security**, scroll down to *"Gigaferry was blocked…"*, click **Open Anyway** and confirm.
- *Or* run once in Terminal:
  ```bash
  xattr -dr com.apple.quarantine /Applications/Gigaferry.app
  ```

This happens once for each new version you download.

**Google says "Google hasn't verified this app".** That's expected when you sign in with **your own Google key**: it's your own app, under your own Google account. Click **Advanced → Go to Gigaferry (unsafe)**, tick the Google Drive box, then **Continue**.

**"Access blocked: … has not completed the Google verification process" / `Error 403: access_denied`.** Your own key is still in **Testing**, where only accounts listed as test users may sign in. In Google Cloud open **Google Auth Platform → Audience**, click **Publish app → Confirm** (the status should read *In production*), then sign in again. You don't need Google's verification for personal use. Adding yourself as a test user also works, but then see the next point. If you just clicked *Cancel* on Google's page, try again.

**Signed out every 7 days.** Google ends sign-ins after 7 days for apps left in **Testing**. Publish your app as above, then sign in once more with **Remotes → Re-authorize…**. Nothing in your Drive changes.

**Slow uploads or `Rate Limit Exceeded` with Quick start.** rclone's shared key is used by every rclone user at the same time, so Google throttles it. Gigaferry retries by itself, but your own key avoids most of this: **Remotes → Use my own key…** (about 5 minutes, free). Your files, queue and history stay as they are.

**Uploads stopped at about 750 GB.** Google lets each account upload about 750 GB per day. Gigaferry pauses uploads to that account and continues by itself, usually within 24 hours. Downloads keep working in the meantime, and the live monitor shows how much you've uploaded in the past 24 hours. This is Google's limit, and no app can raise it.

**`operation not permitted` when backing up a card.** macOS blocked access to the card. Click **Open Privacy Settings** on the task, or go to **System Settings → Privacy & Security → Files and Folders** and allow Gigaferry to access **Removable Volumes**.

**Other sign-in errors** (`invalid_client`, `redirect_uri_mismatch`, *Google Drive API has not been used…*, `invalid_grant`, port `53682` already in use, the sign-in page never comes back): see the [error table in the Google setup guide](docs/setup-google.md#troubleshooting). Gigaferry explains most of them in **Help / About → Troubleshooting**, with a fix button where one exists.

**Still stuck?** In Gigaferry open **Help / About → Copy diagnostics**, then **Report a problem** and paste it into the form. Diagnostics only go to your clipboard. Sign-in tokens, secrets, client IDs, emails and your user name are removed, but please look it over before posting.

## FAQ

**What is the fastest way to upload large files to Google Drive on a Mac?**
Use a client that uploads many files in parallel and doesn't copy files into a local cache first. Gigaferry runs up to 32 transfers at once with Drive-tuned chunk sizes, so folders with many files (photo cards, projects, archives) can saturate a fast home connection.

**How do I download an entire Google Drive folder quickly, without it being zipped?**
Open the folder in Gigaferry's **Browse** tab and drag it to Finder, or right-click → *Download to…*. Files download in parallel, large files use multiple streams, and there's no zip-and-wait step.

**Is Gigaferry available in my language?**
Gigaferry speaks English, 简体中文, 繁體中文, 日本語, 한국어, Español, Français, Deutsch and Português (Brasil). It asks on first launch and recommends your Mac's language; change it any time in Settings → Language.

**How do I move a file to another folder in Google Drive from a Mac?**
In Gigaferry's **Browse** tab, right-click the file or folder → *Move to…*, click the destination in the folder tree and choose **Move Here**. It's a move inside Drive (nothing is re-uploaded), it asks before replacing anything with the same name, and ⌘Z undoes it.

**How do I stop `.DS_Store` and `._` files from uploading to Google Drive?**
Gigaferry filters system junk automatically: `.DS_Store`, `._*` (AppleDouble), `.Spotlight-V100`, `.fseventsd`, `.Trashes`, `.TemporaryItems`, `Thumbs.db`, `desktop.ini` and more. You can turn it off in Settings.

**Why is my Google Drive upload only a few hundred Mbps when I have gigabit internet?**
The Google Drive website and desktop app move only a few files at a time, and each file waits for its own start-up and confirmation, so a fast line sits idle between files. This is especially bad with thousands of small photos, where the speed bounces up and down. Gigaferry keeps dozens of files in flight and checks them in parallel, so the connection stays full.

**Why does Google Drive for desktop take up so much "System Data" on my Mac?**
The official app keeps a local cache of your Drive, which macOS often counts as "System Data" in Storage settings. Gigaferry doesn't sync or cache anything: files stream directly between your disk and Google Drive.

**How fast can I upload to Google Drive with my internet?**
Try the [live speed check](https://brendanc321.github.io/cloudferry-site/#speedcheck). It measures one connection against many in parallel, recommends a Gigaferry preset, and estimates how long a card or a terabyte will take. Inside the app, the speed test on the **Speed & network** page measures your real speed to your own Drive.

**What happens if a 200 GB upload to Google Drive is interrupted?**
Gigaferry continues it. For files of 1 GB or more it saves its position as it goes, so after a dropped connection, a crash or a restart it asks Google how much has arrived and sends only the rest. Downloads work the same way. Google keeps an unfinished upload for about a week; after that the file starts again. When the file is complete, its checksum is compared with Google Drive's.

**Can I use two Google accounts, or my company's Shared drives, in one app?**
Yes. In **Browse**, click **Add Google account…** and sign in with the other account (for example your company's Google Workspace). Each account shows its My Drive, its Shared drives and Shared with me, and any Shared drive can be a backup destination. Tip: if the browser signs you straight into your usual account, choose *Use another account* on Google's page or use a private window.

**How do I find and delete duplicate files in Google Drive?**
Open **Organize**, pick the account or folder and let it scan. Duplicates are matched by checksum, so only truly identical files are grouped. Choose which copy to keep and click *Move to Trash*: the others go to the Google Drive Trash, so you can still restore them. The same page finds large files, `.DS_Store`-style junk and empty folders.

**Can I preview RAW photos or scrub through video in Google Drive without downloading?**
Yes. Press Space in Browse. Photos open from Drive's preview and load the original only when you zoom in, with the camera, lens and exposure info in the side panel. Videos stream with frame-by-frame stepping, J/K/L shuttle, in/out points, clip export and frame grabs. Camera formats AVFoundation can't play (MXF, BRAW, R3D) show a poster and a Download button.

**Does it mount Google Drive as a disk?**
Not as a mounted volume. Gigaferry gives you a Finder-style window for Google Drive, with thumbnails, Quick Look, folder sizes and drag & drop, without syncing or caching anything on your disk.

**Is there a Google Drive app for Mac that doesn't sync?**
Yes. Gigaferry doesn't mirror or cache your Drive. You browse it like Finder and only transfer what you choose, so it uses no extra disk space.

**Can I back up an SD card or SSD directly to Google Drive?**
Yes. Plug it in: Gigaferry asks for the shoot date, project and camera, then streams the files straight from the card into a folder like `2026.11.25 Brand Film/Cam A/`, keeping the card's own structure. A second card from the same camera goes into `Cam A/Card 2`. Prefer the old `CardName_date` folders? Choose **Classic** in **Settings → Card backups**. Other drives and folders can simply be dragged onto the window.

**Can I back up only some clips from a memory card?**
Yes. In the **Back up cards** window click **Choose…** and pick by type (Video, RAW, Photos, Audio, Proxies), by shooting day, or by folder. Sidecar and index files come along automatically, and clips made of several files stay together. A partial backup is marked **Partly backed up**, so you won't mistake it for a full one.

**When is it safe to format my camera card after uploading to Google Drive?**
When Gigaferry shows **Verified · safe to format**. That only appears when the whole card was uploaded and the latest check against Drive passed. Partial backups, failed checks and cards that haven't been checked never get it. If the card was unplugged before the check, the task says **Insert card to verify** and finishes the check when you plug it back in.

**What happens if I unplug a card in the middle of an upload?**
The task waits for that card ("Insert card 'Untitled' (64 GB)…"). Plug the same card back in, even if macOS mounts it somewhere else, and it continues without re-sending the files that were already done. Gigaferry recognises the card itself, so a different card with the same name is never uploaded by mistake.

**How do I access "Shared with me" files or open a Google Drive link on Mac?**
Click **Shared with me** in the Browse sidebar, or **Open shared link…** and paste the link. You can preview, download, and upload into folders you have edit access to.

**What is Google Drive's 750 GB daily upload limit?**
Google allows each account to upload about 750 GB per day. Gigaferry detects when you hit it, pauses uploads to that account, and continues by itself later (usually within 24 hours). It keeps count of the past 24 hours for each account, and downloads aren't affected.

**How do I limit Google Drive upload speed on a Mac?**
Use the **Speed** menu in Gigaferry's Transfers header or menu bar: Full speed, 50, 20 or 5 MB/s, or pause for an hour or until 23:00. It applies right away, without restarting the transfer. For a daily timetable, set a speed schedule in Settings.

**When I upload into someone else's shared folder, whose storage does it use?**
In Google Drive, files count against the storage of whoever **uploads (owns)** them. Uploading into a friend's folder uses your storage, and a friend uploading into yours uses theirs.

**How do I update Gigaferry?**
Choose **Gigaferry → Check for Updates…**. If there's a new version, **Download** opens its GitHub release page. Quit Gigaferry, then drag the new version into Applications and choose **Replace**. Or open the new version straight from the disk image: it offers to quit the old one if it's still running, then to move itself into Applications. Your queue, settings and Google Drive connection are kept. You can also turn on a weekly check (off by default).

**Is Gigaferry a GUI for rclone?**
Yes. It's a native macOS front-end for rclone. It bundles the official rclone binary and talks to it locally, so you get rclone's power and reliability without the command line. It also works with your existing rclone remotes.

**Does it work with Dropbox, OneDrive, S3 or other clouds?**
Yes, with any cloud rclone supports (70+). Google Drive is set up entirely inside the app. For other clouds, **Remotes → Add a cloud** opens rclone's own setup questions in Terminal for you. Some extras, like thumbnails, sharing and Shared with me, are Google Drive specific.

**Is it safe? Where are my credentials stored?**
Gigaferry has no servers and no telemetry. Your Google sign-in is stored only in your local rclone config (`~/.config/rclone/rclone.conf`), and files go directly between your Mac and your cloud. The code is open source, so you can check it.

**Why does macOS say it can't verify Gigaferry?**
The app is free and not notarized by Apple. Allow it once in **System Settings → Privacy & Security → Open Anyway** (see [Install](#install)).

**Does it run on Intel Macs or Windows?**
Currently Apple Silicon Macs on macOS 13+. Intel and Windows builds are not available yet.

## Privacy

There are **no servers, no accounts, no analytics and no telemetry**.

- **Your sign-in stays on your Mac.** Google tokens live in your local rclone config.
- **Your files go directly** from your Mac to your cloud.
- **Thumbnails, sharing and the account name** shown in the app come from Google's API, called from your Mac with your own sign-in.
- **Update checks** send one anonymous request to GitHub (no cookies, no identifiers), only when you click *Check for Updates…* or turn on the weekly check.
- **Copy diagnostics** only goes to your clipboard, with tokens, secrets, emails and your user name removed.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`). No Xcode project is required.

```bash
git clone https://github.com/brendanc321/Gigaferry.git
cd Gigaferry
./Scripts/build_app.sh        # downloads rclone (checksum-verified), builds build/Gigaferry.app
open build/Gigaferry.app
./Scripts/make_dmg.sh         # optional: package a DMG
```

The app is written in Swift with AppKit, with no third-party Swift dependencies. It runs `rclone rcd` on 127.0.0.1 with a random port and password, and controls it through rclone's remote-control API.

## Contributing & support

Bug reports, feature ideas and pull requests are welcome. Please [open an issue](https://github.com/brendanc321/Gigaferry/issues). For bugs, **Help / About → Copy diagnostics** in the app gives us most of what we need.

Guides: [Getting started](docs/getting-started.md) · [Connect to Google Drive / your own Google key](docs/setup-google.md)

### ⭐️ If Gigaferry saves you time, please star the repo. It helps other people find it.

## Credits & license

- Gigaferry is released under the [MIT License](LICENSE).
- It bundles [rclone](https://rclone.org) (MIT License, © Nick Craig-Wood and contributors); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- Gigaferry is an independent project. It is not affiliated with or endorsed by Google, Dropbox, Microsoft or Amazon. Google Drive is a trademark of Google LLC.

<details>
<summary><b>简体中文简介</b></summary>

**Gigaferry 是一款免费开源的 Mac 版 Google Drive（谷歌云端硬盘）客户端，主打速度。**
- **多线程上传和下载**：最多 32 个文件同时传输，大文件下载自动分成多条连接，能把家里的千兆宽带跑满；不同步、不占本机缓存，连接 Google Drive 不用命令行。
- **像访达一样浏览谷歌网盘**：图片和视频有缩略图，空格键预览，视频在线播放，文件夹大小自动算好；拖放就能上传、下载、移动。
- **共享功能齐全**：可以浏览「与我共享」，打开朋友发来的分享链接直接下载，也能把文件夹共享给别人。
- **备份储存卡和移动硬盘**：一键把 SD 卡、SSD 备份到谷歌网盘，多卡排队整夜挂机，自动处理每天约 750 GB 的上传上限，传完逐个核对文件。
- **其他云盘**：基于 rclone，同样支持 Dropbox、OneDrive、S3 等 70 多种云存储。

**1.8 新功能**
- **大文件从断点接着传**：1 GB 以上的文件，上传到 Google Drive 或从 Google Drive 下载时，断网、闪退、重启或拔了卡之后，都从上次的位置接着传，不用从头来。传完和 Google Drive 的校验码比对。可以在「设置 → 极客 → 可靠性」里改成 4 GB、16 GB 或关掉。
- **「速度与网络」页**：实时画出数据正往哪里走。每一股沙是一路传输，越快沙越密、跑得越快；鼠标放上去看具体数字。测速也在这一页。

**1.6 新功能**
- **9 种界面语言**：简体中文、繁體中文、English、日本語、한국어、Español、Français、Deutsch、Português。第一次打开先选语言（标出你 Mac 的语言为「推荐」），接着是 6 张带动画的功能介绍；以后在「帮助 → 查看教程…」里还能再看。
- **右键「移动到…」**：在「浏览网盘」里右键 →「移动到…」，弹出的文件夹树已经展开到你现在的位置，路径再深也是点一下目标、按「移到这里」就完成。最近移到过的文件夹做成快捷按钮。
- **同名不再被直接替换**：移动（包括拖放）遇到同名的，先问你：两个都留（移过去的改名为 `clip 2.mp4`）/ 替换（旧的进 Google Drive 回收站）/ 跳过。
- **⌘Z 撤销移动**：同一个账号里的移动可以撤销、⇧⌘Z 重做，名字也会改回去；编辑菜单新加了「撤销 / 重做」。
- **设置 →「上传到哪里 · 怎么命名」**：拖进选好的文件夹时直接放进去还是建日期子文件夹；快速备份直接放、每天一个日期文件夹，还是外接硬盘按「盘名_日期」分开；网盘里已有同名文件时把旧的挪到 `_Gigaferry-replaced`（默认）、两个都留、覆盖或不传。带实时预览。
- **简单 / 极客**：设置页默认只显示常用选项，切到「极客」才显示全部传输参数。
- **修复**：从外接硬盘把文件拖进浏览页的某个文件夹，以前会被套上「盘名_日期/盘里的整条路径」，现在直接放进那个文件夹。

**1.5 新功能**
- **多个 Google 账号 + 共享云端硬盘**：个人和公司账号并排显示，每个账号下有「我的云端硬盘」、它的共享云端硬盘和「与我共享」；共享云端硬盘可以直接作为储存卡备份的目的地。账号可以起个好记的名字。
- **整理网盘**：扫描一次，找出重复文件（按校验码比对）、最占空间的文件、`.DS_Store` 这类系统杂项和空文件夹；还能把照片和视频按日期归到文件夹里、批量重命名。删掉的东西一律先进 Google Drive 回收站，可以恢复。
- **照片 / 视频查看器**：照片可以放大看原图，侧边显示相机、镜头、光圈、快门、ISO 和拍摄地点；视频支持 J/K/L 变速、逐帧、设入出点导出片段、保存当前画面。
- **访达右键上传**：在访达里右键文件 →「服务 → Upload with Gigaferry」。
- **修复**：浏览网盘的列表视图拖进一次文件之后，就拖不进去了，要重启 App 才行。

**1.4 新功能**
- **首次设置向导**：第一次打开会一步步带你连上 Google Drive，连上之前会真的测试一次，并显示连的是哪个 Google 账号。
- **按拍摄命名**：插卡后在「备份储存卡」窗口填拍摄日期（自动读取片段的拍摄时间）、项目、子场次和机位，网盘里的文件夹像 `2026.11.25 品牌片/第二天/Cam A/`，卡里原来的目录结构保留。同一机位的第二张卡放进 `Cam A/Card 2`，不会混在一起；想要原来的「卡名_日期」，在「设置 → 储存卡备份」里选「经典」。
- **只备份卡里的一部分**：点「挑选…」，按类型、按拍摄日或按文件夹挑片段；附属文件和卡的索引文件会自动带上，只备份了一部分的卡不会显示「可放心格式化」。
- **「可放心格式化」更可信**：只有整张卡都备份了、而且最近一次校验通过才会显示。卡不在的时候显示「插卡后校验」，插回去自动校验。
- **认卡不认名**：上传途中拔了卡，任务会等这张卡；插回去（哪怕挂载位置变了）接着传，已传完的不重传；同名的另一张卡不会被误传。
- **「全部完成」总结卡**：整个队列传完给一张总结（传了多少、用时、平均和峰值速度、哪些卡可以格式化、哪些要处理），只发一条通知；没在传的时候速度马上归零。
- **出错说人话**：每种错误一句话说明原因，附一个修复按钮（打开隐私设置、打开网盘回收站、只重试出错的文件等）。
- **浏览网盘显示文件夹大小**：后台自动计算并记住；备份进行中会先等，不和上传抢。
- **实时限速**：传输队列顶部和菜单栏的「速度」菜单：全速、50 / 20 / 5 MB/s、暂停 1 小时、暂停到 23:00，立即生效。
- **检查更新、移到「应用程序」**：Gigaferry 菜单里的「检查更新…」只向 GitHub 发一个匿名请求，下载按钮只是打开发布页；从安装盘直接打开时，会提出把自己移到「应用程序」。

**开始使用**
1. 从 [Releases](https://github.com/brendanc321/Gigaferry/releases/latest) 下载 DMG，把 Gigaferry 拖进「应用程序」。App 没有经过苹果公证，第一次打开会被拦下：点「完成」，再到「系统设置 → 隐私与安全性」点「仍要打开」。
2. 第一次打开会出现设置向导，选一种连接方式：
   - **快速开始**（约 1 分钟）：用 rclone 内置的公用通道，在浏览器里登录就能用。适合先试用、传少量文件。公用通道很多人同时在用，会被 Google 限速，也随时可能被停用。
   - **你自己的 Google 通道**（约 5 分钟，免费）：跟着 App 里的清单在 Google Cloud 里建一个只有你在用的通道。经常备份储存卡、一次传几百 GB、或者老是遇到限速时选这个。详见 [设置自己的 Google 通道](docs/setup-google.md#中文)。
   - 以后随时可以在「我的网盘 → 用我自己的通道…」切换，网盘里的文件、队列和历史都不受影响。
3. 插上储存卡，会出现「备份储存卡」窗口，填好拍摄日期、项目和机位，点「开始备份」；别的文件夹直接拖进窗口就行。显示「已校验 · 可放心格式化」后再格式化储存卡。

**常见问题**：「Google 尚未验证此应用」用自己的通道时是正常的，点「高级 → 转至 Gigaferry（不安全）」；“Access blocked” / `access_denied` 或每 7 天就要重新登录，说明你的通道还在「测试」状态，去 Google Cloud 的 Audience 页点「发布应用」；用快速开始时上传慢、报 `Rate Limit Exceeded`，是公用通道被限速，换成自己的通道就好；每个账号每天上传约 750 GB 后会自动暂停上传，之后自动继续（下载不受影响）；储存卡报 `operation not permitted`，点任务上的「打开隐私设置」；其他错误见 [设置指南里的错误对照表](docs/setup-google.md#常见问题排查)，或在 App 的「帮助 / 关于 → 常见问题排查」里查。还是不行：「帮助 / 关于 → 拷贝诊断信息」，再点「报告问题」。

**界面语言**：第一次打开时选择（会推荐你 Mac 的语言）；以后在「设置」最上面的「语言」里随时切换，立即生效。更详细的中文说明见 [开始使用](docs/getting-started.md#中文)。

下载：[Releases](https://github.com/brendanc321/Gigaferry/releases/latest)

</details>
