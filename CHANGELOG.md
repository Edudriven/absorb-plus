# Changelog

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
