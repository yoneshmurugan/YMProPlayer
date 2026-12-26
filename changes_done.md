# YM Pro — Changelog

Concise log of shipped features and fixes by version.

---

## Version 2.4.1

### Cloud Storage & Progressive Streaming
- **Direct pCloud OAuth 2.0 & Share Link REST API:** Stream and index pCloud folders (`my.pcloud.com` / `e.pcloud.com` OAuth and `u.pc.cd` / `u.pcloud.link` public share links) over HTTPS without mounting pCloud Drive.
- **Progressive Chunked HTTP `Range` Streaming:** Added `CloudProgressiveStream`, `FLACStreamDecoderWorker`, and `AVStreamDecoderWorker` so uncached stereo cloud tracks start playback after the first 256 KB chunk (~0.5s prebuffer) and commit into a rolling LRU disk cache (`250 MB` / `500 MB` / `1 GB`).
- **HTTP Byte-Range Tag Extraction:** Added `ExtractMetadataFromStream` (`CallbackRangeIOStream` 64 KB LRU chunk cache in `MetadataBridge.cpp`) to read tags, ReplayGain, lyrics, and artwork during scans without downloading full tracks.
- **Cloud Library, Playback & Metadata Sync:** Isolated `ymcloud://` tracks from local pruning, preserved cloud tracks in `.m3u8` export/import, added virtual `Hierarchy` / `Tracks` browsing, cloud context menus (`Open Folder in pCloud Web`, `Reveal Cached Audio in Finder`, `Copy Cloud URI`), and optional background tag re-upload for OAuth FLAC tracks.

### UI, Playback & Polish
- **60 FPS Playback UI Polling:** Upgraded `PlaybackViewModel` progress polling to 60 Hz isolated in `PlaybackProgressState`, plus an inline streaming buffer indicator on Now Playing & Full-Screen progress bars.
- **Monochrome Pro UI Refresh:** Unified `Settings → Library` (`Cloud Storage`), `Settings → About`, `What's New`, `Audio Signal Path`, and pCloud browser sheets into a clean single-tone macOS layout, plus an **Equalizer Studio** opener in `Settings → Audio` and an **`ATMOS JOC`** status indicator in the sidebar output card.
- **Bug Fixes:** Fixed **Next → Play** resuming the previous track mid-load and fixed **Tracks** column sorting for **Plays**, **★**, **Genre**, **Bit Rate**, and **#**.

---

## Version 2.3.3

### Multichannel & Spatial Audio
- **Multichannel Engine & Spatial Binaural Modes:** Added 5.1 / 7.1 / 7.1.4 decoding (`MultichannelFLACDecoder`, `AVAssetReader` `MPEG_5_1_A`, `SpatialAudioEngine` + `SpatialMixerRenderer`), Dry Studio zero-reverb mode, discrete > 2ch HDMI/AVR LPCM output, and opt-in System Atmos (`AVPlayer`) support for Atmos JOC tracks with `ATMOS JOC` / Dolby-style badges.
- **Cloud-Safe FUSE Scanning & Reliability:** Added automatic Cloud-Safe 1x sequential scanning with mount-drop pause/resume, FSEvents filtering for remote/FUSE volumes, selective Database Reset options, and startup spatial metadata backfill.

### Community & UI Improvements
- **Per-Output Auto-EQ Lock & Pre-Roll:** Saves/recalls EQ and crossfeed profiles per output device and adds configurable DAC sample-rate pre-roll (`0–1000 ms`).
- **Apple Music-Style Navigation & Metadata Editing:** Compact Now Playing bar, static `Listen Now` with refresh, Finder-style `Hierarchy` column view with per-folder shuffle, album/artist metadata & artwork editing, synced Lyrics/Queue right panel, Light Mode contrast fixes, and menu bar **Open YM Pro** action.

---

## Version 2.3.2

- **Local Wi-Fi Browser Remote:** Pair any phone or tablet browser via QR code or PIN (`Settings → Remote`) with DNS-rebinding guards, Keychain-backed pairing, Keep Mac Awake toggle, library search, queue reordering, DAC switching, and Signal Path PNG export.

---

## Version 2.3.1

### Audio Engine & DSP
- **Live Signal Path & Share Card:** Inspect the 6-stage pipeline from sidebar or Now Playing pills, switch DACs directly, and copy or export a Retina PNG card.
- **AutoEq Equalizer Studio (`⌘E`):** 10-band EQ modal with preamp headroom, crossfeed, 87 bundled presets, EqualizerAPO `.txt` import, and sample-rate-aware biquad recalculation.
- **Repeat & Folder Shortcut:** Added persisted Repeat (`Off` / `All` / `One`) with gapless edge handling, plus `File → Add Music Folder…` (`⌘O`).

### Library & Playlists
- **Online Artist Portraits & Bios:** Keyless Deezer/MusicBrainz/Wikipedia enrichment with custom photo picker, album/track fallback artwork, collapsible bios, and Settings toggle.
- **Custom Smart Playlists:** Live SQLite rule builder (`ALL`/`ANY` rules, preview counts, dynamic sorting/limits) with an FTS5 insert/update trigger fix.
- **Playlist Portability & Hierarchy Actions:** `.m3u` / `.m3u8` / `.pls` import/export and drag-and-drop, plus a Hierarchy `+` button and recursive folder play/queue menus.

### UI & Performance
- **Listen Now Hero Card & Carousels:** Continue Listening hero card with ambient backdrop, carousel chevron buttons, Heavy Rotation grid, and click-only track menus.
- **Unified Artist & Album Panes:** Matched Artist Detail to the trailing Liquid Glass slide-over, fixed Album Detail corner clipping and direct-switch track refreshes, and kept panes open on play.
- **Search (`⌘F`), Mini-Player & Contrast:** Auto-focused Search with thumbnails/format badges, interactive Mini-Player scrubber and toggles, and Light/Dark contrast fixes.
- **Scroll & Render Performance:** Eliminated `Listen Now` vertical scroll lag via fixed-height carousels, vertical scroll forwarding, lightweight hover overlays, larger `ImageCache`, and isolated `30Hz` polling.

### Support & Distribution
- **Support Tab & What's New Sheet:** Added startup `What's New` sheet, StoreKit 2 Tip Jar (`$0.99`–`$24.99`), sidebar `Support YM Pro` pill, and an automatic `YM Pro Direct` scheme (`Direct` build configuration) that replaces Apple Tip Jar with GitHub Sponsors and adds a GitHub **Check for Updates** button without touching App Store builds.
- **Build & Community Setup:** Targeted macOS 14.0+, enabled Hardened Runtime on `YM Pro Widget` for Direct Distribution, and added `.github` Sponsors, issue templates, and release config.

---

## Version 2.2.2

### Audio Engine & Hardware Routing
- **Sample Rate & Cold-Start Reliability:** Fixed first-track cold-start rate sticking, Studio Display 48kHz lockups via transient Hog Mode, and added a max-rate / integer-downsample guard.
- **Hot-Plug Auto-Switching & Multi-Channel DSP:** Added `"System Default (Auto-Switch)"` for automatic speaker/headphone transitions (including under Hog Mode) with exact-timestamp resume and safe 512-frame interleaved/non-interleaved rendering.
- **Hardware Volume & Lock Controls:** Added DAC hardware volume control, Hog Mode F11/F12 media keys, active-only `Hog Mode` / `Bit-Perfect` pills, locked Touch Bar/Mini-Player controls, and clean `false` first-launch defaults.
- **Network Drive Stability:** Offloaded decoder init off the main thread and added 50% hysteresis rebuffering to eliminate stalls and stuttering on slow network shares.

### Library, Scanning & Queue
- **Finder Drag-and-Drop & Queue Controls:** Drop files or folders directly onto the player, bar, queue, inspector, or playlists (`⌥` to play immediately without DB clutter), plus Clear Queue and row removal.
- **Scanner & FSEvents Fixes:** Fixed 50-track batch rollbacks, SQLite `LIKE` wildcard escaping, deleted-file pruning, orphan album/artist cleanup on tag edits, and lifted the 5,000-track view cap with full-DB totals.
- **Shuffle & Metadata Sync:** Added Fisher-Yates shuffle/unshuffle restoring original order, 40-track double-click queue window, live metadata refresh in queue/player, and persistent Album Detail state.

---

## Version 2.2 (Golden Gate Update)

- **Liquid Glass & Floating Island UI:** Overhauled the player bar and overlays with native macOS `.glassEffect` materials and hover scrubber expansion.
- **Render Flicker Fix:** Isolated high-frequency `playbackVM` timer updates to leaf views to stop Settings tab bar flickering and constraint loops.
- **Finder Integration & Support Hub:** Added Finder "Open With" file association for ephemeral playback and a GitHub Issues feedback link in Settings.

---

## Versions 1.0 – 2.1.0

- **CoreAudio HAL & DSP Engine:** Built mixer-bypassing bit-perfect playback, lock-free gapless ring buffer (fixing early 3s track cutoffs), 10-band EQ + Bauer Crossfeed, and Universal Binary (`arm64` + `x86_64`) support.
- **Library, Scanner & Tagging:** Added FSEvents auto-watching (with offline NAS safety and play-count/favorite preservation), `Album Artist` compilation grouping and artist credit SQL fixes, SQLite-paginated `Tracks` table with multi-key sorting and resizable/reorderable columns, and an ID3/FLAC metadata editor.
- **Views & Windows:** Added audio waveform seekbar, Grid/List toggles, drag-reorderable Up Next queue inspector (fixing queue sync lag), always-on-top Mini-Player, and customizable Light/Dark glass themes.
