# Privacy Policy

**Absorb+** — Audiobook, Ebook & Podcast Player

Last updated: November 29, 2026

## Overview

Absorb+ is a media player that connects to your own libraries — self-hosted servers, cloud storage accounts, local device files, or public podcast feeds. The developer does not operate any backend server, does not collect usage data, and does not run analytics or crash reporting of any kind.

This policy describes what data the app stores on your device, what it transmits, and to whom.

---

## Data Stored on Your Device

The following is stored locally on your device only:

- Server URLs and authentication tokens for your Audiobookshelf / BookOrbit accounts
- Google Drive, MEGA, or OneDrive credentials (OAuth tokens) for Direct Cloud libraries
- Playback preferences (speed, sleep timer, equalizer settings, skip intervals)
- Downloaded audiobook, ebook, and podcast episode files for offline use
- Cached cover images, book metadata, and author portraits
- Listening progress, reading progress, bookmarks, notes, and listening stats
- Recent internet search queries (up to 10 entries, stored locally and clearable anytime)
- Locally exported `.absorb` backup files (if you use the backup feature)

---

## Network Communication

Absorb+ communicates only with the services described below. No data is routed through any developer-operated server.

### Your own servers and storage

- **Your Audiobookshelf server** — library data, streaming, playback sync, and account management. Only contacted if you sign in with an Audiobookshelf account.
- **Your BookOrbit server** — same as above for BookOrbit accounts.
- **Google Drive** — audiobook/ebook file access, folder scanning, and OAuth sign-in. Only contacted if you use Google Drive as your library backend.
- **MEGA** — audiobook/ebook file access, folder scanning, and credentials. Only contacted if you use MEGA as your library backend.
- **OneDrive (Microsoft)** — audiobook/ebook file access, folder scanning, and OAuth sign-in. Only contacted if you use OneDrive as your library backend.
- **Your configured OIDC/SSO provider** — only if you choose to sign in via SSO on an Audiobookshelf server that uses it.

### Firebase (Google) — Direct Cloud users only

If you sign in with a Google account to use Google Drive as your library backend, Absorb+ uses **Firebase Authentication** and **Cloud Firestore** (both Google services) to:

- Authenticate your Google account using Firebase Auth (your Google UID and email are used)
- Sync and back up your playback progress, reading progress, listening stats, library configurations, book metadata, and app settings across your devices via Firestore

This data is stored in Google's Cloud Firestore under your Firebase Auth UID. It is not shared with the developer or any third party. MEGA and OneDrive users sync directly within their own storage and do not use Firebase.

For Google's privacy practices, see [https://policies.google.com/privacy](https://policies.google.com/privacy).

### Metadata and enrichment services

The following public APIs are contacted to fetch audiobook metadata, series information, author portraits, and upcoming release data. No account information or personal data is sent to these services.

- **Audnexus** (`api.audnex.us`) — audiobook metadata and series data by ASIN
- **Audible's public catalog** — series, release dates, and book details (no Audible account required)
- **Apple iTunes Search API** — podcast directory search (only if you search for podcasts)
- **OpenLibrary** (`openlibrary.org`) — author metadata and cover images
- **Wikidata** (`wikidata.org`) — author disambiguation and portrait lookup
- **Wikipedia** (`en.wikipedia.org`, `commons.wikimedia.org`) — author portrait images

### Update checks

If you install Absorb+ from GitHub Releases, the app periodically checks the **GitHub API** (`api.github.com/repos/Edudriven/absorb-plus/releases`) for new versions. No personal data is sent; only a standard HTTPS request is made. You can disable this in Settings.

### Chromecast

If you initiate casting, Absorb+ communicates with **Google Cast devices on your local network** only. No data is sent to Google's servers.

### Podcast feeds

If you subscribe to podcasts, Absorb+ fetches RSS feeds directly from the podcast publisher's server. No account information is involved.

### Peer-to-Peer / Torrent Downloads

If you use the optional internet search or torrent download feature, Absorb+ connects directly from your device to the configured search source, public BitTorrent trackers, DHT nodes, and peers. As with any BitTorrent client, your device's IP address is visible to connected peers and trackers during active downloads. No traffic or search history is sent to any developer-operated server.

---

## Data Not Collected

Absorb+ does **not** use:

- Analytics platforms (no Firebase Analytics, Mixpanel, Amplitude, or similar)
- Crash reporting services (no Sentry, Crashlytics, or similar)
- Advertising networks or data brokers
- Any developer-operated backend server

---

## Children's Privacy

Absorb+ does not knowingly collect any information from children under 13.

---

## Changes to This Policy

Any updates to this policy will be reflected on this page with an updated date.

---

## Contact

For questions about this privacy policy, open an issue in the GitHub repository:

[https://github.com/Edudriven/absorb-plus](https://github.com/Edudriven/absorb-plus)
