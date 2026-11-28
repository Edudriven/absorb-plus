<p align="center">
  <img src="android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png" width="96" alt="Absorb+ Classic Icon">
</p>

<h1 align="center">Absorb+</h1>

A modern, card-based audiobook, ebook, and podcast player — supporting **Audiobookshelf**, **BookOrbit**, and **Direct Cloud** libraries (**Google Drive**, **MEGA**, and **OneDrive**) without needing a self-hosted server.

> Absorb+ is a modified fork of [Absorb](https://github.com/pounat/absorb) by Nathan Poulson, extended with Direct Cloud backends, automatic cloud sync & disaster-recovery backups, direct podcasts, and player/library enhancements.

## Screenshots

<p align="center">
  <img src="screenshots/1.jpg" width="200">
  &nbsp;
  <img src="screenshots/2.jpg" width="200">
  &nbsp;
  <img src="screenshots/3.jpg" width="200">
</p>
<p align="center">
  <img src="screenshots/4.jpg" width="200">
  &nbsp;
  <img src="screenshots/5.jpg" width="200">
  &nbsp;
  <img src="screenshots/6.jpg" width="200">
</p>

## Features

- **Card-based player** — full-screen "Absorbing" cards replace the traditional player screen
- **Direct Cloud libraries** — stream and sync audiobooks & ebooks directly from **Google Drive**, **MEGA**, or **OneDrive** (Beta) with no server required
- **Cloud auto-save & cross-device sync** — automatically saves and syncs your connected libraries, enriched book metadata, manual edits, listening & reading progress, bookmarks, and stats across devices (via Firebase for Google Drive, or directly inside your MEGA / OneDrive storage)
- **Direct podcasts** — search, subscribe to RSS podcast feeds directly without a server, download/stream chaptered episodes, and sync podcast progress across clouds
- **Audiobookshelf & BookOrbit** — connect to your self-hosted Audiobookshelf or BookOrbit servers with multi-account switching
- **Offline & local playback** — download books or scan local device folders for offline listening and reading
- **Built-in E-reader** — read EPUB/PDF ebooks alongside audiobooks with separate audio & ebook progress tracking
- **Cloud & local backup/restore** —
  - Manual cloud snapshots for Direct Cloud libraries, progress, stats, and enrichment cache
  - Separate Cloud App Settings Backup with restore indicator & first-visit prompt
  - Local `.absorb` backup export and direct `.absorb` file import (optionally including Audiobookshelf/BookOrbit accounts; cloud tokens are excluded for security)
- **Metadata & author enrichment** — Audible/OpenLibrary/Wikidata/Wikipedia enrichment, multi-layer disambiguated author portraits, and manual metadata/author editing
- **Sleep timer** with visual fill bar countdown, auto-sleep scheduling, and shake-to-reset
- **Playback speed & equalizer** — fine-grained speed slider, per-book speed memory, and built-in audio EQ
- **Auto-rewind, bookmarks & notes** — configurable pause rewind, bookmarks, and per-book/episode notes
- **Android Auto** — browse and listen from your car
- **Chromecast** — cast playback to Google Cast devices
- **Listening stats & achievements** — track listening/reading history, goals, and milestones
- **Homescreen widgets & car mode** — now-playing widgets and large-button driving UI

## Install

[![Get it on GitHub](https://img.shields.io/badge/Get_it_on-GitHub-blue?style=for-the-badge&logo=github)](../../releases)

Download the latest APK from the [GitHub Releases](../../releases) page.

## Android Auto

Absorb+ supports Android Auto for browsing and listening from your car. Because GitHub APKs are installed outside Google Play, enable unknown sources in Android Auto:

> 1. Open **Android Auto** settings on your phone
> 2. Tap **Version** at the bottom repeatedly to enable Developer mode
> 3. Tap the three-dot menu (top right) and select **Developer settings**
> 4. Enable **Unknown sources**

## Requirements

- An [audiobookshelf](https://www.audiobookshelf.org/) / BookOrbit server **or** a Google Drive / MEGA / OneDrive account (or local audiobook/ebook files)
- Android 7.0+

## License

Based on [Absorb](https://github.com/pounat/absorb) — Copyright (C) 2026 Nathan Poulson.  
Modified and maintained as **Absorb+**.

This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License along with this program. If not, see <https://www.gnu.org/licenses/>.
