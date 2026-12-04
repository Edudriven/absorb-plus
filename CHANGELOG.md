# Changelog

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
