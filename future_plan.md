# YM Pro - Future Roadmap & Feature Plan

This document outlines the finalized next-milestone features and longer-term roadmap for YM Pro.

---

## 🎯 Next Milestone (Aligned & Planned)

**0. Album Detail Corner Radius UI Fix**
* **Description:** Fix sharp top corners on the right-side `AlbumDetailView` pane and its material backdrop/artwork clipping (`RoundedRectangle(..., style: .continuous)`), matching the rounded corners of the album grid cards.

**1. Sidebar Output & Live Audiophile Signal Path Popover (replacing `Add Folders`)**
* **Description:** Remove the bottom-left `Add Folders` button from the sidebar (`Settings -> Library`, `LibraryView` empty state, and `HierarchyView` `+` handle folder addition) and replace it with a sleek **Live Output & Signal Path Card** showing the active output device, sample rate/bit depth, and mode badge.
* **Signal Path Popover:** Clicking either the Sidebar card or the format/quality badges in `NowPlayingBar` opens a Roon/Audirvana-style **Signal Path Popover** showing real stages (`Source -> ReplayGain -> EQ & Preamp / Crossfeed -> Integer Downsample -> Volume -> CoreAudio HAL Output`), overall lossless quality badge, Quick Output Device Switcher, and Bit-Perfect / Hog Mode toggles.

**2. Playlist Export & Import (`.m3u` / `.m3u8` / `.pls`)**
* **Description:** Standard Extended UTF-8 `.m3u8` export (`#EXTM3U` / `#EXTINF`) and `.m3u`/`.m3u8`/`.pls` import (via file picker and drag-and-drop), resolving DB tracks by path, indexing valid external on-disk tracks via `LibraryScanner`, and reporting missing paths.

**3. Hierarchy Folder Queue & Playlist Actions**
* **Description:** Right-clicking any folder in `HierarchyView` (Grid & List) recursively collects nested audio tracks in natural path order and exposes **Play**, **Shuffle Play**, **Play Next**, **Add to Queue**, **Add to Playlist**, and **Show in Finder**.

**4. Custom Smart Playlists (Rule Builder)**
* **Description:** SQLite-backed dynamic rule builder (`Match ALL / ANY` across Genre, Artist, Album, Year, Format/Codec, Sample Rate, Bit Depth, Play Count, Favorite, Date Added, Folder Path + Sort By & Track Limit) updating automatically alongside built-in Favorites, Top 50, and Hi-Res Smart Playlists.

**5. Bundled AutoEq Headphone Presets, Preamp & Dedicated EQ Modal**
* **Description:** Add atomic `eqPreampDB` headroom gain and sample-rate coefficient invalidation (`eq_lastSampleRate`) in Core Audio DSP, bundle a searchable AutoEq Fixed-10-Band Headphone Preset dataset (`31.5 Hz – 16 kHz` + recommended Preamp) plus custom user presets, and present controls in a dedicated EQ Setup Modal.

---

## 🔴 High Priority (Core Audio & UX Needs)

**6. Audiophile 32-Band Parametric EQ Studio**
* **Description:** Upgrade the C/C++ DSP layer to 64-bit (`float64`) arbitrary Parametric EQ filters (`Peak`, `Low/High Shelf`, `HPF`, `LPF`, `Bandpass`, `Notch`), interactive frequency-response curve graph, full parametric AutoEq + EqualizerAPO `.txt` profile import, and per-device auto-preset switching.

**7. Fortify Gapless Transition Scrubbing State Machine**
* **Description:** Refine the state machine in `PlaybackViewModel` and the HAL engine so that seeking (scrubbing) during a cross-track transition never freezes or stalls the playback thread.

**8. ReplayGain Calculator & Writer**
* **Description:** Build a dedicated C/C++ loudness analysis integration to calculate ReplayGain (`REPLAYGAIN_TRACK_GAIN` / `REPLAYGAIN_ALBUM_GAIN`) and write tags back to physical FLAC/audio files.

**9. Repeat Modes, Sleep Timer & Player Keyboard Shortcuts**
* **Description:** Add `Repeat Off / Repeat Queue / Repeat One`, fade-out Sleep Timer (`15m / 30m / 60m / End of Track`), and responsive player shortcuts (`Space`, `←/→` seek, etc.).

**10. Batch / Album-Wide Metadata & Artwork Editor**
* **Description:** Allow editing Artist, Album, Album Artist, Year, Genre, and Artwork across multiple selected tracks or an entire album at once.

---

## 🟡 Medium Priority (Engagement & Advanced Tools)

**11. DLNA & AirPlay 2 Casting**
* **Description:** Built-in protocol support to cast audio streams to networked AV receivers, smart TVs, or HomePods.

**12. Last.fm / ListenBrainz Scrobbling**
* **Description:** Background syncing of listening history to tracking services.

**13. Audio Upsampling / Resampling (SoXR / CoreAudio)**
* **Description:** Add optional audiophile-grade DSP upsampling before sending audio to the DAC.

---

## 🟢 Low Priority (Nice-to-Haves & Ecosystem)

**14. Built-in Format Converter**
* **Description:** Export FLAC albums as ALAC, MP3, or AAC to a target folder.

**15. Companion Mobile Remote Control App (iOS & Android)**
* **Description:** Connect over local Wi-Fi to control playback and browse the queue from the couch.

**16. External Streaming Integrations (Qobuz / Tidal / Apple Music)**
* **Description:** Unify supported streaming APIs alongside the local FLAC library.

**17. Home Assistant & Music Assistant Integration**
* **Description:** Local API/provider integration for smart-home automation.

**18. Windows / Cross-Platform Port**
* **Description:** Evaluate open-sourcing or porting core engine logic to Windows.

---

## ✅ Recently Shipped
* **Colibri-Style Drag & Drop:** Finder files & folders drop ephemerally onto Player / Bar / Queue / Inspector (with `⌥ Option` / idle replace-and-play vs append + Clear/Remove controls) or import onto playlists.
* **Playlist & Queue Shuffle:** Fisher-Yates shuffle across `NowPlayingBar`, `PlaylistEditorView`, and Playlist context menus, plus 40-track double-click queue window and full-DB track header totals.
