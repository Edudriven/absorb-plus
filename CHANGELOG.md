# Changelog

## v2.18.0 (build 1384)

### What's New
- **Built-in Torrent Downloader & Internet Search**: Search online directly from the Library search bar (after 3+ characters, with paginated "Load more results") or Downloads screen, preview live seeders/leechers and 100% swarm availability before downloading, and download audiobooks/companion ebooks via magnet links or `.torrent` files.
- **Smart Media Filtering & Zero-Garbage Staging**: Automatically skips non-media files (`.nfo`, `.txt`, archives, etc.) to download only audio (`.mp3`, `.m4a`, `.m4b`, `.opus`, `.aac`, `.flac`, `.ogg`), companion ebooks (`.epub`, `.pdf`, `.kepub`), and cover images, with seeding disabled and atomic import into **Local Books** only after 100% completion.
- **1-Tap Downloads & Per-Book Notifications**: Added a Downloads/Torrents button with active badge in the Library header, a `Books | Torrents` switcher in Downloads with batch Pause/Resume/Cancel/Clear, per-book progress notifications, infinite-peer-search setting, and recent internet search history.
- **Torrent Wishlist & Cloud Sync**: Heart items from Internet Search or Torrent Preview to save them to a persistent **Wishlist** tab (`Queued | Completed | Wishlist`) with live **Download / Queued / Already in Local Books** status buttons, removal confirmation, manual **Clear**, and cross-device cloud sync.
- **Encrypted Sharing**: Share Wishlist items, Podcast feeds, and individual public RSS Podcast episodes as self-contained, AES-256-GCM encrypted links (`absorb-share.pages.dev`) that open directly from WhatsApp, Telegram, or Email.
- **Offline Podcast Grouping, Single Absorbing Card & Prev/Next**: When offline, the Podcasts library groups downloaded episodes under their respective podcast show (preserving full cover art, author, and description), hides non-downloaded episodes in the **Episodes** view, keeps a single Absorbing card per podcast show, and steps Prev/Next cleanly through downloaded episodes on-device.
- **Podcast Unsubscribe & Long-Press Menu**: Long-pressing a podcast show in the Library opens its actions menu with **Share podcast**, **Unsubscribe** (with confirmation and optional download cleanup) for standalone RSS shows, new-episode position picker, and hide/show finished episodes.
- **Segmented Storage Breakdown, Free Up Space & Downloads Sorting**: Added a whole-device segmented storage bar in **Settings → Storage Used** and **Downloads**, a dynamic **Free up space** cleanup dialog for finished books (any origin) and 30+ day old cloud/server downloads, and sorting by Recent, Name, or Size in **Downloads → Books**.
- **Top-Bar Connection Toggle Hidden by Default**: Hid the top-bar online/offline connection toggle by default; it can be revealed anytime from **Server Admin → Danger Zone → Show Connection Toggle in Top Bar** and is included in local/cloud backups.

### Bug Fixes
- **Instant Pause & Faster 2nd-Card Resume**: Fixed delayed pause and playback start when resuming a different Absorbing card by firing `pause()` before diagnostics/Bluetooth checks, skipping EQ preset blocking before play, and honoring pause requests mid-load.
- **Local Books Stats in Server Admin**: Server Admin now computes and displays accurate book count, total size, and duration for **Local Books** across all backends.
- **Local Books Chapters, Refresh, Rediscovery & Permanent Delete**: Extracted embedded chapters and synthesized multi-track chapters for local/torrent books, consolidated `local_books/` under one folder entry, fixed pull-to-refresh on **Local Books** to rescan local folders, surfaced previously removed local books via rediscovery, and clarified **Delete Permanently** / **Remove** dialog labels across torrent, local, ABS, and BookOrbit books.
- **Paged Book Details Chapters & On Device Badges**: Paginated Book Details chapters to 10 at a time (`Previous 10` / `Next 10`) to prevent UI lag on large books, and showed **On Device** instead of Download in both Book Details and long-tap Quick Actions for local/torrent books.
- **Chapter Lookup on Local Books**: Fixed applying looked-up chapters to local books.
- **Downloads Library Filtering & Sorting**: Fixed **Downloads → Books** hiding kept/downloaded items when **All Libraries** is selected or when Google Drive kept ebooks had legacy item-ID library tags.
- **Accurate File Associations & External `.torrent`/Magnet Opening**: Restricted **Open with** to supported audiobook, ebook (`.epub`, `.pdf`, `.cbz`, `.mobi`, `.azw3`, `.azw`, `.fb2`, `.kepub`), `.absorb`, and `.torrent` files (no longer appearing for `.apk` or unrelated files), fixed opening `.torrent` `content://` files from external apps, enabled swarm/file probing for `.torrent` files (skipping redundant probes when already queued or in Local Books), and prevented stale detached-activity white screens on re-entry.
- **Smoother Home & Library Refreshes**: Kept cached Home sections visible during background reloads, skipped redundant user-info refreshes on direct-cloud sessions that caused ~60s empty flashes, and pruned removed/unsubscribed items during in-place Library refreshes so unsubscribed podcasts disappear immediately.
- **Podcast Library & Share Fixes**: Fixed unsubscribing from new episodes so notifications and button toggle states update persistently, and fixed batch-deleting selected podcasts.
- **Local Podcast Cover Cache & Capped Image Decoding**: Podcast show artwork is downloaded once, resized off the UI thread to at most 500px JPEG (`podcast_covers/`), and used as a fast local/offline fallback across show grids, episode lists, episode details, and Downloads, with capped decode sizes (`memCacheWidth: 600` / `maxWidthDiskCache: 800`) across podcast network images.

## v2.17.0 (build 1315)

### What's New
- **Open Local Books & Audiobooks Directly in the App**: You can now open `.mp3`, `.m4a`, `.m4b`, and `.epub` files (plus `.absorb` backups) from any file manager with Absorb+. Opened files are imported into a single unified **Local Books** library (with deduplication, embedded cover/metadata extraction, background enrichment, Authors/Narrators/Series browsing, in-app search, and single/batch removal), and the book details sheet opens automatically once ready.
- **Cross-Device Library & Book Edit Sync**: Cloud libraries (Google Drive, MEGA, OneDrive) and in-app book metadata/cover edits now sync across devices on startup and refresh, with live updates across the Library grid, Absorbing card, Book Details sheet, and Quote Share cards.
- **Smart Cold-Start Tab**: Automatically opens on the **Library** tab on startup when nothing is in the Absorbing queue.
- **Large Download Confirmation (> 1 GB)**: Prompts with the book size in GB before downloading audiobooks larger than 1 GB.
- **In-App What's New & Fixes Viewer**: View release notes and bug fixes directly inside the app from Settings or update prompts.

### Bug Fixes
- **Eliminated Main-Thread ANR Freezes & High-Memory Crashes**: Moved `CoverAccents` color extraction off the UI thread into a background isolate with bounded concurrency, capped `ImageCache` at 64 MB / 150 images, constrained `BookDetailSheet` cover decode sizes, and skipped redundant `getUser` HTTP calls on direct-cloud backends (`gdrive://`, `mega://`, `onedrive://`).
- **Faster Cold-Start Responsiveness**: Deferred non-critical startup service initialization off the blocking launch path and skipped Audiobookshelf HTTP ping/authorize checks on direct-cloud session restore.
- **Faster Large Book Detail Sheet**: Capped initial chapter rendering at 25 rows with a "Show all N chapters" toggle for books with 30+ chapters.
- **Server Admin Library Sync, Icons & Deletion Warning**: Refreshed the library list immediately after renaming a library, displayed custom Server Admin library icons in both Server Admin and library switchers, and added backend-aware book count warnings when deleting a library in Server Admin.
- **Author Links Reflect Local Metadata Overrides**: Updating a book's author via local metadata lookup now updates structured author/narrator links as well.
- **Fixed Black/Garbled Quote Share Images**: Added an opaque base layer behind covers, capped blur sigma and export `pixelRatio`, and waited for frame settle before capturing.
- **Clearer Cloud-Missing Label**: Updated the missing-cloud-book banner from `Removed from Google Drive` to `Device Only • Not on Cloud Storage`.

## v2.16.0 (build 314)

### What's New
- **Upgraded PDF Reader UI & Navigation**: Aligned the PDF reader with the EPUB reader—title bar progress bar, crisp in-PDF search bar with match navigation & close button, Bookmark / Notes / TOC bottom bar, and a compact 10-color floating selection pill.
- **PDF Highlights, Bookmarks, History & Quote Sharing**: Added text-selection highlights with persisted bounding boxes, tap-on-highlight dialog (color picker, note, quote image share, delete), Share Quote button in the Highlights tab, and cloud-synced reading history for both EPUB and PDF.
- **Dynamic Read / Read Along Default**: Combined audiobook + ebook cards now default to **Read** and remember the last-used mode per book.

### Bug Fixes
- **Hindi (Devanagari) Fonts & Shaping Across the App**: Bundled `NotoSansDevanagari` and `NotoSerifDevanagari`, zeroed Material 3 `TextTheme` `letterSpacing` on body/title/label styles, scoped `@font-face` + left-alignment in EPUB WebViews, aligned `HtmlDescription` in podcast/episode details, fixed Hindi ID3 UTF-8 decoding, and rendered Hindi quote share cards cleanly.
- **Hindi PDF Highlight Extraction & Painting**: Recovered inter-word spacing from character bounding gaps, snapped highlight edges to full word boundaries, merged overlapping same-line highlight rects into a single paint pass, and decoded legacy Shusha, Kruti Dev 010, and unmapped `ArialUnicodeMS` CID Hindi PDFs cleanly.
- **PDF & EPUB Reader Responsiveness**: Sped up EPUB page curl and tap responsiveness, prevented long-press text selection from turning pages, fixed chapter sheet sizing, and recorded PDF history only on explicit jumps and exit.
- **Absorbing Queue, Hybrid Cards & Playback Controls**: Fixed ebook cards missing from Absorbing or demoted to 2nd position after closing the reader, kept audio controls visible on combined ebook + audiobook cards (even on long books with low ratio), blocked audio-only fullscreen player for ebook-only cards, synced pause button state immediately, prevented stale position flash on resume, and scrolled Absorbing to the promoted ebook card on exit.
- **Podcasts, Author Portraits & Cloud Backends**: Added live progress updates and loading spinner for filtered podcast feeds, improved author portrait matching (including single-word/redirected names like Premchand, cache `author_img_v4_`), hid the ABS `v2.38.0` update pill and ABS-only empty state for Google Drive/MEGA/OneDrive accounts, fixed duplicate items on filtered pull-to-refresh, and resolved missing `parents` in Google Drive Changes API.

## v2.15.1 (build 313)

- Initial Absorb+ v2.15.1 release.
