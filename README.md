<p align="center">
  <img src="ytsplayer/Assets.xcassets/Logo.imageset/logo.png" width="180" alt="YM Pro Logo" />
</p>

<h1 align="center">YM Pro</h1>

<p align="center">
  <strong>Bit-Perfect Audiophile Music Player for macOS</strong>
</p>

<p align="center">
  <a href="#"><img src="https://img.shields.io/badge/Platform-macOS%2013.0+-blueviolet?style=flat-square" alt="Platform" /></a>
  <a href="#"><img src="https://img.shields.io/badge/Architecture-Apple%20Silicon-orange?style=flat-square" alt="Architecture" /></a>
  <a href="#"><img src="https://img.shields.io/badge/Engine-CoreAudio%20HAL-critical?style=flat-square" alt="Engine" /></a>
  <a href="#"><img src="https://img.shields.io/badge/License-MIT-green?style=flat-square" alt="License" /></a>
</p>

<p align="center">
  <a href="https://apps.apple.com/in/app/ym-pro/id6804453207?mt=12">
    <img src="https://img.shields.io/badge/Mac_App_Store-Download-black?style=for-the-badge&logo=apple" alt="Download on the Mac App Store" />
  </a>
  &nbsp;
  <a href="https://github.com/sponsors/yoneshmurugan">
    <img src="https://img.shields.io/badge/Sponsor-%E2%9D%A4-ea4aaa?style=for-the-badge&logo=githubsponsors" alt="Sponsor YM Pro on GitHub" />
  </a>
</p>

---

YM Pro is a native macOS music player meticulously engineered for audiophiles. It bypasses the macOS system mixer entirely, taking exclusive hardware-level control of your DAC to deliver **true bit-perfect playback** — pure, untouched, exactly as the artist intended.

If you own high-resolution FLAC files and a premium external DAC, standard players silently resample your audio in the background. **YM Pro doesn't.**

---

## ✨ Features

| Feature | Description |
|---|---|
| **Bit-Perfect CoreAudio HAL** | Custom C++ engine talks directly to your audio hardware, completely bypassing the macOS system mixer. |
| **Exclusive Hog Mode** | Locks your DAC so no system alerts or other apps can interfere with your listening session. |
| **Dynamic Sample Rate Switching** | Automatically changes your hardware's sample rate on-the-fly to match each track (44.1kHz → 96kHz → 192kHz). |
| **Native FLAC Decoding** | High-performance C++ decoder with gapless, zero-latency playback on a dedicated background thread. |
| **Hi-Res Badges** | Automatically detects and displays bit-depth/sample-rate info with dynamic Hi-Res Audio badges. |
| **Glassmorphism UI** | Stunning dark interface built 100% in SwiftUI with ambient gradients, blur effects, and smooth animations. |
| **Folder Hierarchy Browser** | Navigate your music library exactly as it's organized on disk — no forced "Album/Artist" view. |
| **Playlists** | Create, manage, and drag-and-drop tracks into custom playlists. |
| **Instant Search** | Full-text search powered by SQLite FTS5 across titles, artists, albums, and file paths. |
| **Touch Bar & Media Keys** | Full playback control from your keyboard and MacBook Touch Bar with live track info. |
| **macOS Widget** | Now Playing widget for your desktop via WidgetKit. |
| **Intro Splash** | Premium animated logo intro on app launch. |

---

## 🏗️ Architecture

```mermaid
graph TD
    subgraph UI["SwiftUI Layer — macOS 13+"]
        CV["ContentView"]
        NPB["NowPlayingBar"]
        FSP["FullScreenPlayer"]
        HV["HomeView · LibraryView · ArtistsView"]
    end

    subgraph VM["ViewModel Layer"]
        PVM["PlaybackViewModel — Queue · Shuffle · Repeat · Gapless"]
        LVM["LibraryViewModel"]
        SVM["SearchViewModel"]
    end

    subgraph Engine["Playback Engine — Swift + C++"]
        HAL["CoreAudioHALEngine — Hog Mode · Sample Rate · Exclusive Access"]
        DEC["AVDecoderWorker C++ — libFLAC Decoder · Background Thread"]
    end

    subgraph Data["Data Layer"]
        MB["MetadataBridge C++ TagLib — Artwork · ID3v2 · Vorbis Comments"]
        DB["GRDB SQLite + FTS5 — Library · Playlists · Play Counts"]
    end

    subgraph HW["Hardware"]
        DAC["macOS CoreAudio HAL — Your DAC or Speakers"]
    end

    UI --> VM
    PVM --> HAL
    HAL --> DEC
    DEC --> DAC
    LVM --> DB
    LVM --> MB
    SVM --> DB
    PVM -.->|Track Metadata| DB
```

**Key layers:**
- **UI Layer** — SwiftUI with `NavigationSplitView`, custom glassmorphism, and `NSVisualEffectView` bridges.
- **Playback Engine** — A Swift `CoreAudioHALEngine` class that configures `AudioDeviceID`, sets the hardware sample rate, acquires Hog Mode, and feeds PCM buffers via an `IOProc` callback.
- **Decoder** — A C++ `AVDecoderWorker` using `libFLAC` to decode FLAC frames on a background thread, piping interleaved PCM into a lock-free ring buffer.
- **Metadata** — A C++ `MetadataBridge` using `TagLib` to extract Vorbis Comments, ID3v2 tags, embedded artwork (FLAC Picture blocks, APIC frames, MP4 cover art).
- **Database** — GRDB (SQLite) with FTS5 full-text search, batch upserts, and play count tracking.

---

---

## 📦 Prerequisites

| Requirement | Version |
|---|---|
| macOS | 13.0 (Ventura) or later |
| Xcode | 16.0 or later |
| Homebrew | Latest |
| Apple Silicon | Required (arm64) |

---

## 🚀 Build from Source

```bash
# 1. Install dependencies
brew install xcodegen flac taglib

# 2. Clone the repository
git clone https://github.com/yoneshmurugan/Player.git
cd Player

# 3. Generate the Xcode project
xcodegen generate

# 4. Open in Xcode
open "YM Pro.xcodeproj"
```

Select **My Mac** as the destination and hit **⌘R** to build and run.

> **Note:** The FLAC and TagLib libraries are linked from `/opt/homebrew/lib`. If you installed Homebrew to a non-default location, update the `HEADER_SEARCH_PATHS` and `LIBRARY_SEARCH_PATHS` in `project.yml`.

---

## 🎧 Usage

1. Launch YM Pro.
2. Open **Settings** (gear icon in the sidebar).
3. Click the folder icon and select the directory containing your audio files (`.flac`, `.mp3`, `.m4a`, `.wav`, `.aiff`).
4. Your library is instantly scanned — browse by **Albums**, **Artists**, **Tracks**, or **Folder Hierarchy**.
5. Toggle **Bit-Perfect Mode** in Settings to enable exclusive DAC access and hardware sample rate switching.

---

## 🗂️ Project Structure

```
Player/
├── project.yml                 # XcodeGen project definition
├── ytsplayer/
│   ├── App/                    # App entry point, bridging header, Info.plist
│   ├── Assets/                 # Intro video, Hi-Res badge
│   ├── Assets.xcassets/        # App icon, logo
│   ├── Engine/                 # CoreAudioHALEngine, AVDecoderWorker (C++), MetadataBridge (C++)
│   ├── Model/                  # Track, Album data models
│   ├── Utilities/              # ImageLoader, helpers
│   ├── ViewModel/              # PlaybackViewModel, LibraryViewModel, SearchViewModel
│   └── Views/                  # All SwiftUI views
├── ytsplayerWidget/            # macOS WidgetKit extension
├── ytsplayerTests/             # Unit tests
└── GRDB/                       # Local GRDB SQLite package
```

---

## ❤️ Support Development

YM Pro is **100% free and MIT open source** — all audiophile features (Bit-Perfect CoreAudio HAL, Hog Mode, AutoEq, Signal Path, Smart Playlists) are included with no subscriptions or paywalls.

If YM Pro improves your listening setup and you'd like to support Apple Developer fees, DAC compatibility testing, and ongoing updates:
- **GitHub:** [Sponsor via GitHub Sponsors](https://github.com/sponsors/yoneshmurugan) (`0%` platform fee for open-source maintainers)
- **Mac App Store Build:** Open **Settings → About → Support YM Pro** for an optional native In-App Tip Jar

<!-- Optional: If you add Buy Me a Coffee later, uncomment in .github/FUNDING.yml and here:
[![Buy Me a Coffee](https://img.shields.io/badge/Buy_Me_a_Coffee-FFDD00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=black)](https://buymeacoffee.com/your_handle)
-->

---

## 🤝 Contributing

Pull requests are welcome. For major changes, please open an issue first to discuss what you would like to change.

---

## 📄 License

This project is licensed under the [MIT License](LICENSE).

---

<p align="center">
  <sub>Built with ❤️ by <a href="https://github.com/yoneshmurugan">Yonesh</a></sub>
</p>
