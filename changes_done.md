# YM Pro — Changelog

Concise log of shipped features and fixes by version.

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
