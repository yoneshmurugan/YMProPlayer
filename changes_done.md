# YM Pro - Completed Features Log

This document tracks major features and architectural improvements that have been successfully implemented into YM Pro.

## Core Audio & Architecture

**1. Bit-Perfect & DAC Auto-Sample Rate Switching**
* **Status:** Completed
* **Details:** The CoreAudio HAL engine now completely bypasses the macOS system mixer. It dynamically locks the external DAC hardware to the exact sample rate of the currently playing FLAC file, ensuring flawless bit-perfect output.

**2. Gapless Playback & EOF Handling**
* **Status:** Completed
* **Details:** The C-level libFLAC decoding worker uses a lock-free ring buffer and precise frame counting to transition between tracks. Premature audio cutoff (the "3 seconds before end" bug) has been resolved.

**3. Background Folder Auto-Monitoring (FSEvents)**
* **Status:** Completed
* **Details:** The app leverages native macOS `FSEvents` to automatically watch library folders for additions and deletions, keeping the database perfectly in sync without manual scanning.

**4. Clutter-Free Artist Extraction**
* **Status:** Completed
* **Details:** The library scanner uses aggressive delimiter splitting to clean up FLAC `ARTIST` tags, ensuring that "Featured" artists don't spawn duplicate/cluttered profiles in the Artists view.

**5. Nerd-Grade UI & Settings**
* **Status:** Completed
* **Details:** Integrated a dedicated "Audio Engine & Devices" settings panel for granular control over Hog Mode, ReplayGain, Gapless Playback, and Bit-Perfect settings. Removed the bulky logo for a sleek "Add Folders" quick-action button.

**6. Compilation Album Grouping Fix (Album Artist)**
* **Status:** Completed
* **Details:** Updated `LibraryScanner.swift` to properly group `AlbumRecord` using the `Album Artist` tag (or fallback to main artist) so that DJ Mixes and collaboration albums don't fracture into multiple albums in the UI.

**7. Up Next / Queue State Sync Bug**
* **Status:** Completed
* **Details:** Fixed the UI state bug where manually adding tracks to the queue does not correctly or immediately update the visual "Up Next" list, ensuring perfect synchronization between the playback engine and UI.

**8. Network Drive FSEvents Safety**
* **Status:** Completed
* **Details:** Added safety checks in the boot sequence so that if a watched network drive (NAS) is unreachable, the app gracefully ignores it instead of crashing.

**9. Parametric Equalizer (EQ) & DSP Crossfeed**
* **Status:** Completed
* **Details:** Implemented a built-in highly customizable 10-band Graphic EQ and a Bauer "Crossfeed" DSP algorithm directly at the C/C++ audio render layer for optimal lock-free real-time performance. Added a beautiful UI slider module to control it.

**10. Tracks View Multi-Selection & UI Overhaul**
* **Status:** Completed
* **Details:** Re-architected the `TracksView` to use native SwiftUI Table column customizations. Merged quality columns to fit native limits, added explicit file size column and total size headers. Built a robust, custom Shift-Click range selection handler inside the checkboxes that bypasses macOS Table quirks.

**11. Context Menu & File Integration**
* **Status:** Completed
* **Details:** Added in-place "Toggle Favorite" with an animated scale/spring heart icon in the title cell, avoiding full-page reloads. Integrated native "Show in Finder" functionality directly into the Tracks right-click context menu.

**12. Database Preservation on Rescan**
* **Status:** Completed
* **Details:** Fixed a critical data-loss bug in `LibraryScanner.swift` where background auto-watching and manual rescans would blindly overwrite tracks and reset user metrics. Scans now correctly preserve `playCount`, `lastPlayedAt`, and `isFavorite` metrics during upserts.

**13. Adaptive Dark/Light Mode Modals**
* **Status:** Completed
* **Details:** Replaced hardcoded `Color.primary` opacity overlays in `LyricsOverlayView` and `FullScreenPlayerView` with native Apple `Material` (e.g. `.regularMaterial`). This ensures the modals and frosted glass blur adapt perfectly and legibly whether the user's macOS system is in Light Mode or Dark Mode.

**14. Tracks View Multi-Key Chronological Sub-sorting**
* **Status:** Completed
* **Details:** Updated the `TracksView` in-memory sorting layer to support deep multi-key sub-sorting. When sorting the massive tracks list by Artist or Album, the engine now correctly cascades the sort (`Artist -> Album -> Disc Number -> Track Number`), preventing conceptual albums from scrambling out of order.

**15. Tracks View Quality & Type Sorting Logic**
* **Status:** Completed
* **Details:** Re-wrote the column sorting logic in `TracksView` to support perfect "Quality" cascading. Sorting by the Quality column now cascades correctly via: `Sample Rate -> Bit Depth -> Bitrate -> Album -> Disc Number -> Track Number`. Sorting by "Type" now correctly groups files by extension (FLAC/MP3/M4A) and sub-sorts by Album.

**16. ID3 & FLAC Metadata Editor UI**
* **Status:** Completed
* **Details:** Built a dedicated, natively styled Metadata Editor directly into the Lyrics/Metadata modal. Users can directly view and edit tags like Title, Artist, Album, Genre, Composer, and BPM without leaving the app.

**17. Table Column Resizing & Reordering**
* **Status:** Completed
* **Details:** Added `TableColumnCustomization` bindings and customization IDs to the SwiftUI `Table` in the Tracks view. This unlocks native macOS QoL features, allowing users to resize, reorder, and hide columns.

**18. Advanced Audio Waveform Seekbar**
* **Status:** Completed
* **Details:** Built a custom `WaveformGenerator` and `WaveformView` inside `NowPlayingBar`. It reads sparse chunks of the audio file to rapidly render a visual, interactive waveform representation of the track instead of a standard linear slider.

**19. Track View Performance & Pagination**
* **Status:** Completed
* **Details:** Refactored the SwiftUI Table and database queries to use strict lazy-loading and GRDB pagination. Replaced in-memory Swift sorting with optimized SQL `ORDER BY` execution. Implemented `.onAppear` infinite scrolling and added `fetchDistinctFilePaths()` to dramatically speed up folder tree rendering without loading massive track arrays.

**20. View Modes (List vs. Grid Toggle)**
* **Status:** Completed
* **Details:** Allowed users to toggle between the current Grid view (portraits/covers) and a dense List view for the Artists and Albums pages.

**21. Now Playing Inspector & Liquid Glass UI**
* **Status:** Completed
* **Details:** Added a collapsible right sidebar inspector showing the "Up Next" queue and large album artwork. Upgraded the background to natively use macOS `ultraThinMaterial` for an Apple Music-style liquid glass frosted effect. Built a custom Drag-and-Drop system to visually reorder the playing queue. Polished the window size logic so sidebars auto-collapse on smaller screens, preventing overlapping content.

**22. Artist Library Metadata Aggregation Fix**
* **Status:** Completed
* **Details:** Fixed the SQL logic in `AppDatabase.swift` that calculates album and track counts. Artists now properly get credit for tracks if they are the Track Artist *or* if they are the Album Artist of the track's album (fixing the "3 Albums, 0 Songs" bug).

**23. Custom Theming Engine & Accent Colors**
* **Status:** Completed
* **Details:** Built a comprehensive theme engine allowing users to pick custom UI accent colors and toggle the intensity of the glassmorphism blur in both Light and Dark mode, making the app feel uniquely theirs.

**24. Mini-Player "Always on Top" Mode**
* **Status:** Completed
* **Details:** The existing mini-player window (launched from the bottom playback bar) now automatically sets its NSWindow level to .floating and joins all spaces on appear. This means it floats above every other app window and follows you across all Mission Control desktops and full-screen spaces.

**25. Legacy Intel MacBook Support (Universal Binary)**
* **Status:** Completed
* **Details:** Configured the Xcode project to build as a Universal Binary (`arm64` + `x86_64`) and lowered the macOS deployment target to support older Intel-based Macs. Expands the user base to audiophiles who still use older Intel Macs as dedicated media servers or desktop setups.

## Version 2.2 (Golden Gate Update)

**26. "Floating Island" Transport UI**
* **Status:** Completed
* **Details:** Modernized the Now Playing bar into a floating, ultra-thin glassmorphic pill detached from the window edges (inspired by macOS Golden Gate paradigms). Added tactile hover expansions to the playback scrubber.

**27. High-Frequency SwiftUI Render Optimization**
* **Status:** Completed
* **Details:** Resolved a severe constraint loop crash and UI flickering (e.g., Settings tab bar flashing 4x/sec). Isolated the high-frequency `@ObservedObject playbackVM` timer ticks away from the main `ContentView` and `SettingsView` shell, pushing the subscriptions down to dedicated leaf components (`DetailContentView` and `AudioTabDSPControls`).

**28. Golden Gate UI (Native Liquid Glass)**
* **Status:** Completed
* **Details:** Complete visual overhaul of the application using native macOS `.glassEffect` (Liquid Glass). Replaced muddy `.ultraThinMaterial` backgrounds with a gorgeous, premium translucent layer across the Now Playing Bar, Queue Popover, Full-Screen Player (Lyrics), and Album Detail overlays.

**29. Native Finder File Association**
* **Status:** Completed
* **Details:** Implemented `.onOpenURL` and `CFBundleDocumentTypes` to allow YM Pro to act as the default audio player on macOS. Double-clicking any supported audio file in Finder instantly launches the app and plays the track ephemerally (without permanently cluttering the user's curated library).

**30. Direct Feedback & Support Hub**
* **Status:** Completed
* **Details:** Added a dedicated "Report Bug / Feedback" integration in the Settings menu that links directly to the project's GitHub Issues page, allowing users to quickly request features or report bugs without heavy analytics tracking.

## Version 2.2.2 (Network Playback Overhaul)

**31. Network Drive Playback Stability**
* **Status:** Completed
* **Details:** Wrapped C++ decoder initialization in detached background tasks to prevent severe UI blocking (e.g., 15-minute beachballs) when loading heavy metadata over high-latency network drives.

**32. Hysteresis Rebuffering Architecture**
* **Status:** Completed
* **Details:** Redesigned the Core Audio ring buffer worker to use Hysteresis Rebuffering. If the network stalls, the engine now cleanly pauses playback and stockpiles a 50% buffer (45 seconds of audio) before resuming, entirely eliminating rapid audio flickering and stuttering on slow internet.

**33. Library Pagination & True Track Counts**
* **Status:** Completed
* **Details:** Fixed an issue where the library view truncated at 5,000 tracks. Restored lazy-loading pagination, and added a highly efficient database-level `COUNT()` query to instantly display the true total track count at the top of the Library view (e.g., "8,000 tracks") regardless of the current pagination offset.

**34. Bit-Perfect Sample Rate Switching & Headphone Route Fix**
* **Status:** Completed
* **Details:** Resolved the "chipmunk audio" bug where macOS system mixer and external monitors (e.g., Apple Studio Display) ignored sample rate switch requests or stayed locked at 48kHz while playing 44.1kHz tracks. Core Audio requires exclusive device ownership (Hog Mode) during sample rate negotiation, particularly when audio tap drivers (like Rogue Amoeba Audio Hijack) or macOS system audio lock the hardware stream format. Transient Hog Mode is now acquired universally before setting nominal sample rates and released immediately after (if persistent Hog Mode is off), ensuring Studio Displays and DACs lock cleanly to the track's sample rate even when Bit-Perfect mode is disabled. Fixed headphone/speaker flip-flop bugs with stable Core Audio UID tracking, automatic route detection, and robust settling deadlines.
**35. Hardware Volume Control & Hog Mode Media Keys**
* **Status:** Completed
* **Details:** Implemented analog/DAC hardware volume control (`kAudioDevicePropertyVolumeScalar`) across the playback engine, UI sliders, and macOS media keys. In Bit-Perfect mode, volume adjustments now directly modulate the hardware DAC output stage without mathematically modifying the 1:1 decoded bitstream, enabling full volume control on headphones and speakers while keeping bit-perfect audio active. Added system-defined media key monitoring (`NX_KEYTYPE_SOUND_UP`, `NX_KEYTYPE_SOUND_DOWN`, `NX_KEYTYPE_MUTE`) that intercepts F11/F12 keyboard volume presses when Hog Mode is active, allowing continuous keyboard volume control even when macOS system audio has locked the device. In non-Hog Bit-Perfect mode, Hog Mode is acquired transiently for the sample rate switch and then released, ensuring native macOS volume keys and system sounds operate completely unhindered.

**36. Automatic Headphone & Speaker Output Device Switching**
* **Status:** Completed
* **Details:** Resolved the issue where connecting or disconnecting headphones required manual device switching in Settings. The player now supports first-class "System Default (Auto-Switch)" mode as the standard operating mode. When playing on internal speakers and headphones are connected, YM Pro detects the macOS default route change, automatically switches to the headphones, and seamlessly continues playback at the current position. When headphones are disconnected, the engine automatically transitions back to internal speakers and resumes playback (or stays ready if paused) without user intervention. Legacy hardcoded device UIDs in UserDefaults are automatically migrated to Auto-Switch, and dedicated external USB DACs remain supported via explicit manual override.

**37. Cold-Start First-Track Sample Rate Switching & Unsupported Hi-Res Guard**
* **Status:** Completed
* **Details:** Fixed the bug where the first track played after launch stayed on the previous macOS Audio MIDI Setup sample rate while subsequent tracks switched properly. `CoreAudioHALEngine.loadTrack` now prefers the decoder-parsed `context.pointee.sampleRate` over stale/hardcoded caller values, checks `availableSampleRateRanges()` upfront, attempts direct sample-rate negotiation before transient Hog Mode, holds transient Hog Mode until after `AudioDeviceStart` and post-start rate verification (`1000ms` timeout + cold-wakeup re-assert), and refuses silent wrong-speed `ratio = 1` fallback with a clear error message when a track exceeds the hardware max rate and Auto-Downsample is off (while applying clean 2x/4x integer decimation when enabled).

**38. First-Launch Defaults & Persistent Mode Sync**
* **Status:** Completed
* **Details:** Changed first-launch defaults for both **Bit-Perfect Mode** and **Hog Mode** to disabled (`false`) across `AudioEngineContext.h`, `PlaybackViewModel`, and `SettingsView`, and ensured toggles from either Settings or the Playback Menu persist in `UserDefaults`.

**39. Volume Lock Rules, Touch Bar Lock & Active Mode Pills**
* **Status:** Completed
* **Details:** Unified volume lock behavior across `NowPlayingBar`, `NowPlayingTouchBar` (`DetailContentView`), `MenuBarAppView` (`MiniPlayerView`), and `ytsplayerApp` media-key/menu shortcuts so volume controls grey out and lock when **Hog Mode + Bit-Perfect** are both active (or in Bit-Perfect mode on a fixed-output DAC without hardware volume), while keeping volume controls active otherwise. Added reactive `@Published` `isHogMode` and `hasHardwareVolume` state on `PlaybackViewModel`, replaced the `"Hardware Volume" / "Fixed Output"` label with active-only `"Hog Mode"` and `"Bit-Perfect"` indicator pills, and updated `NowPlayingTouchBar` to swap in a `"Volume Locked"` Touch Bar item when locked.

**40. Hot-Plug Headphone Auto-Switching Under Hog Mode & Exact-Timestamp Resume**
* **Status:** Completed
* **Details:** Replaced the blanket `isHogMode && isValidOutputDevice` guard in `CoreAudioHALEngine` with `kAudioHardwarePropertyDevices`, `kAudioDevicePropertyDeviceIsAlive`, and `kAudioDevicePropertyDataSource` listeners plus scoped suppression around our own Hog/sample-rate transitions. Plugging or unplugging wired headphones or Bluetooth headsets now switches automatically even when Hog Mode is active, releases Hog Mode cleanly on the old device, preserves explicit external USB DAC locks, and resumes playback at the exact frame timestamp (or reloads cleanly on resume if paused).

**41. Complex Folder Scanning, Metadata/Lyrics Extraction & FSEvents Incremental Sync**
* **Status:** Completed
* **Details:** Fixed silent 50-track batch rollbacks in `LibraryScanner` caused by `albums` unique-key collisions (`(title, artistId, year)`) and `lastInsertedRowID` mismatches, escaped SQLite `LIKE` wildcards (`%`, `_`, `\`) across `LibraryScanner` and `AppDatabase`, held folder security-scoped access across the full scan lifetime, and preserved existing track IDs, `playlist_tracks`, play counts, and favorites on re-scan. Added `AVURLAsset`/`AVAudioFile` metadata fallback, FLAC non-Xiph artwork + ID3v2 `USLT` / MP4 `©lyr` / `.lrc` sidecar lyrics extraction, serial-queue `LibraryWatcher` FSEvents debouncing with file-stability checks, pending rescan queuing, missing-file pruning, and `.libraryDidUpdate` UI refreshes in `TracksView` and `HierarchyView` (plus `LibraryScannerTests` and `PlaybackDefaultsTests`).

**42. Album Metadata Edit Orphan Cleanup & Live Refresh**
* **Status:** Completed
* **Details:** Updated `AppDatabase.updateTrackMetadata(...)` to normalize `artist`/`album`/`albumArtist`, update single-track `albums` rows in place when safe to preserve `albumId`, carry forward artwork fallback, and delete orphaned 0-track `albums` and unused `artists` via `cleanupOrphanedAlbumsAndArtists(in:)` inside the same transaction. Updated `fetchAlbumViewModels()` (and `fetchRecentAlbums`) with `INNER JOIN tracks` + `HAVING COUNT(tracks.id) > 0`, aligned `fetchTracks(forAlbumId:)` across matching album titles, and extended `MetadataBridge.cpp` (`UpdateFLACMetadata` / `ExtractFLACMetadata`) to clear or update `genre`, `comment`, `ALBUMARTIST`, `COMPOSER`, `PUBLISHER`, `ISRC`, and `BPM`. Updated `LyricsOverlayView` (`loadInitialData` / `saveMetadata`) to resolve the track's album by `albumId`, refresh `playbackVM.currentTrack` and matching `playbackVM.queue` items immediately via `fetchTrack(byId:)`, and post `.libraryDidUpdate`.

**43. Persistent Album Detail Pane**
* **Status:** Completed
* **Details:** Removed `onClose?()` from `AlbumTrackRow` tap and `playAll()` in `AlbumDetailView` so clicking a track or Play All keeps the detail pane open (closing only via the `xmark.circle.fill` button). Replaced stale `@State` track caching with a computed `tracks` property backed by an `albumId`-keyed `refreshedOverride` updated on `.libraryDidUpdate` via `AppDatabase.shared.fetchTracks(forAlbumId:)` so switching directly between open albums renders the new tracks immediately.

**44. Full-DB Track Totals, 40-Track Double-Click Queue & Shuffle Playback**
* **Status:** Completed
* **Details:** Added `AppDatabase.fetchTracksTotals(filterPath:)` and `@Published` `totalTrackCount`, `totalTrackDuration`, `totalTrackSize` (`refreshTracksTotals()`) on `LibraryViewModel`, wiring `TracksView` to show full library totals in the header and queue up to 40 tracks (`min(idx + 39, allTracks.count - 1)`) on double-click (`handlePrimaryAction`). Added Fisher-Yates shuffle state and actions (`isShuffled`, `unshuffledQueue`, `toggleShuffle()`, `playShuffled(tracks:)`) in `PlaybackViewModel` preserving the active track at index `0` and restoring original order/index on unshuffle, with Shuffle controls in `NowPlayingBar`, `PlaylistEditorView`, and `PlaylistsView` context menus (including Smart Playlists `-1`, `-2`, `-3`).

**45. USB DAC / Dock Hog Mode Hardening & Multi-Channel/Non-Interleaved Render Callback**
* **Status:** Completed
* **Details:** Hardened `CoreAudioHALEngine.acquireHogMode()` with a single `75ms` (`usleep(75_000)`) contention retry and diagnostic logging (`OSStatus`, device ID/UID, and `currentHogOwnerPID`). Updated `registerDeviceChangeListener()` in System Default auto-follow mode so active playback/loading with Hog Mode on a valid, alive device ignores spurious `kAudioHardwarePropertyDefaultOutputDevice` rebounds while still allowing genuine hot-plug topology changes or newly connected headphone jacks, and guarded `loadTrack` / `performDeviceRouteSwitch` with `loadGeneration` and `isLoadingTrack`. Rewrote `AudioDevice_RenderCallback` (`AudioDeviceRenderCallback.c`) using real-time-safe `RENDER_CHUNK_FRAMES` (512) stack chunks to support single-buffer mono/stereo/`>2ch` interleaved and multi-buffer non-interleaved (`mNumberBuffers > 1`) `AudioBufferList` layouts without buffer overruns.

**46. Colibri-Style External File/Folder Drag-and-Drop & Queue Clear/Remove Controls**
* **Status:** Completed
* **Details:** Added `LibraryScanner.expandAudioURLs(from:)` (recursive folder scan skipping hidden files, natural `localizedStandardCompare` sort, deduplication), `extractTracks(from:)` (negative ephemeral track IDs with zero SQLite writes and retained security-scoped URLs), and `importExternalURLsForPlaylist(_:intoPlaylistId:)` (DB import + persisted security bookmarks + playlist append). Wired `PlaybackViewModel.handleExternalDrop(urls:replaceAndPlay:)`, `removeFromQueue(itemId:)`, `removeFromQueue(at:)`, and `clearQueue()` (guarding ephemeral `track.id <= 0` against DB writes). Added `.fileURL` drop targets with `⌥ Option`/idle replace-vs-append across `DetailContentView`, `NowPlayingBar`, `QueueView`, and `NowPlayingInspectorView`, plus unified `.ytsplayerTrack`/`.fileURL` drops in `PlaylistEditorView` and `ContentView` sidebar playlists and Clear Queue / Remove from Queue controls in `QueueView` and `NowPlayingInspectorView`. Verified all `23/23` unit tests pass (`** TEST SUCCEEDED **`) across `LibraryScannerTests` (9), `PlaybackDefaultsTests` (9), and `RingBufferTests` (5) via `xcodebuild test`.

## Version 2.3.1

**47. Album Detail Corner Clipping & Version 2.3.1 Bump**
* **Status:** Completed
* **Details:** Fixed sharp top corner bleed in `AlbumDetailView.swift` and `DetailContentView.swift` by clipping `artworkView` before its `RoundedRectangle(cornerRadius: 12, style: .continuous)` mask, clipping the top header with `UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24, style: .continuous)`, and clipping both the root `AlbumDetailView` container and `DetailContentView` material backdrop to `RoundedRectangle(cornerRadius: 24, style: .continuous)`. Bumped `MARKETING_VERSION` to `"2.3.1"` and `CURRENT_PROJECT_VERSION` to `"15"` across `project.yml`, `YM Pro.xcodeproj/project.pbxproj`, `ContentView.swift`, `SettingsView.swift`, and `ytsplayerApp.swift`, and added `File -> Add Music Folder…` (`⌘O`) and `Playback -> Equalizer Studio…` (`⌘E`) menu commands.

**48. Sidebar Output & Live Audiophile Signal Path Card + Popover**
* **Status:** Completed
* **Details:** Removed the bottom-left `"Add Folders"` button from `ContentView.swift` and replaced it with `SidebarOutputStatusCard` (isolated from 1s `playbackProgress` ticks) displaying the active output device, live sample rate/bit depth, and mode badge. Created `SignalPathPopoverView.swift` presenting a 6-stage live pipeline (`Source Format`, `ReplayGain`, `EQ & Preamp / Crossfeed`, `Sample Rate Conversion`, `Volume Control`, `CoreAudio HAL Output`) with overall lossless quality header, Quick Output Device Switcher, and Bit-Perfect / Hog Mode toggles, triggered from both the sidebar card and clickable format/mode pill clusters in `NowPlayingBar.swift`.

**49. Playlist Export & Import (`.m3u` / `.m3u8` / `.pls`)**
* **Status:** Completed
* **Details:** Added `PlaylistPortability.swift` implementing UTF-8 Extended `.m3u8` export (`exportM3U8`) with absolute or relative paths and `.m3u`/`.m3u8`/`.pls` import (`importPlaylist`) handling `file://` URIs, percent-encoding, relative/absolute resolution, DB track matching, `LibraryScanner` import for unindexed disk tracks preserving order, and missing-path reporting. Wired `"Import Playlist…"`, `"Export Playlist…"`, and `.onDrop(of: [.fileURL])` across `PlaylistsView.swift`, `PlaylistEditorView.swift`, and `ContentView.swift` sidebar playlists.

**50. Hierarchy Folder Queue Actions & Toolbar `+` Button**
* **Status:** Completed
* **Details:** Added `DatabasePool.fetchTracksRecursively(inFolder:)` (escaping SQLite `LIKE` wildcards `\`, `%`, `_` and natural-sorting via `localizedStandardCompare`) and `LibraryViewModel.collectTracksForFolderAction(folderURL:)` (DB tracks merged with `LibraryScanner.shared.extractTracks` for unindexed disk files). Added a compact `+` (`"Add Folder…"`) toolbar button with `.fileImporter` in `HierarchyView.swift` plus unified folder `.contextMenu` actions (**Play**, **Shuffle Play**, **Play Next**, **Add to Queue**, **Add to Playlist**, **Show in Finder**) across both `HierarchyGridItem` and `HierarchyListItem`.

**51. Custom Rule-Based Smart Playlists & FTS5 Trigger Fix**
* **Status:** Completed
* **Details:** Added `SmartMatchMode` (`all`/`any`), `SmartRuleField`, `SmartRuleOperator`, `SmartSortField`, `SmartPlaylistRule`, and `SmartPlaylistDefinition` alongside migration `v9_smart_playlists` in `AppDatabase.swift`, parameterized SQL evaluation (`evaluateSmartPlaylist`, `previewSmartPlaylistCount`, `createSmartPlaylist`, `updateSmartPlaylist`, dynamic counts in `fetchPlaylists`), and `PlaylistManager` bindings. Fixed a critical SQLite FTS5 trigger ordering interaction in `v9_smart_playlists` by scoping `tracks_au` to `AFTER UPDATE OF title ON tracks` so `tracks_set_added_at` updating `addedAt` on insert never fires `tracks_au` prior to `tracks_ai`. Built `SmartPlaylistEditorSheet.swift` and integrated Smart Playlist management into `PlaylistsView.swift` and `PlaylistEditorView.swift`.

**52. Bundled AutoEq Fixed-10-Band Presets, Preamp, Sample-Rate DSP Fix & EQ Studio Modal**
* **Status:** Completed
* **Details:** Added atomic `_Atomic float eqPreampDB`, `float eq_lastSampleRate`, and `AudioEngine_GetEQPreampDB`/`AudioEngine_SetEQPreampDB` in `AudioEngineContext.h`, and updated `AudioDevice_RenderCallback` (`AudioDeviceRenderCallback.c`) to apply `eqPreampDB` headroom gain when `doEQ` is enabled and recalculate all 10 peaking EQ biquad coefficients (and reset delay lines) whenever sample rate changes even with constant gains. Bundled 87 curated 10-band presets in `ytsplayer/Resources/AutoEQPresets.json`, implemented `EQPresetStore.swift` (bundle loading, search, custom preset persistence, `autoPreampDB`, EqualizerAPO `.txt` import) and `PlaybackViewModel` EQ/Preamp/SignalPath APIs, and built `EQModalView.swift` (`"Equalizer Studio…"`) replacing cramped inline sliders in `NowPlayingBar.swift`. Verified all `35/35` tests pass (`** TEST SUCCEEDED **`) across `EQDSPTests` (5), `FolderRecursionTests` (1), `LibraryScannerTests` (9), `PlaybackDefaultsTests` (9), `PlaylistPortabilityTests` (3), `RingBufferTests` (5), and `SmartPlaylistTests` (3) via `xcodebuild test`.

**53. Repeat Mode (`off`/`all`/`one`), Live Favorite Sync & NowPlayingBar / Mini-Player Polish**
* **Status:** Completed
* **Details:** Added `RepeatMode` (`off`, `all`, `one`, persisted under `UserDefaults` key `"repeatMode"`), `@Published var repeatMode`, `cycleRepeatMode()`, and `setCurrentTrackFavorite(_:)` in `PlaybackViewModel.swift`, handling `.one` EOF reload without advancing in `syncFromEngine()`, `.all` wrap-around in `skipNext()` and `skipPrevious()` (`elapsed <= 3.0 && queueIndex == 0`), and gapless pre-enqueue/crossing suppression for `.one` and index-`0` wrap for `.all`. Updated `NowPlayingBar.swift` with `ThemeManager` accent injection, Repeat toggle, live Favorite sync (`.libraryDidUpdate`), hover expand indicator on artwork, and adaptive volume slider tint. Updated `MiniPlayerView.swift` and `MenuBarAppView` with `ImageDownsampler.artworkCacheDirectory()`, adaptive dark gradient scrim, slim interactive scrubber, Shuffle/Repeat/Favorite controls, and `ThemeManager` / `PlaylistManager` environment wiring in `ytsplayerApp.swift`.

**54. Unified Artist Slide-Over Pane, Artist Hover Actions & Light-Mode / Accent Audit**
* **Status:** Completed
* **Details:** Added mutually exclusive `HeroState.selectedArtist` in `DetailContentView.swift` and refactored `ArtistDetailView.swift` from a modal sheet into a trailing Liquid Glass slide-over pane matching `AlbumDetailView` (`130x130` circular artwork, blurred/tinted header, **Play All** + **Shuffle** capsules honoring `themeManager.accentColor.color`, `.ultraThinMaterial` `×` close button, persistent pane on track taps, and `artist.id`-keyed `.libraryDidUpdate` refresh). Upgraded `ArtistsView.swift` (`ArtistCard` hover scale/shadow, frosted Play overlay, active selection ring, and `ArtistContextMenu` on both grid and list rows) and audited `AlbumDetailView.swift` and `ContentView.swift` sidebar `.tint(...)` for Light/Dark Mode contrast and `ThemeManager` accents.

**55. Listen Now Hero Card, Hover Carousels, Search Polish & `⌘F` Shortcut**
* **Status:** Completed
* **Details:** Upgraded `HomeView.swift` with `ContinueListeningHeroCard` above Quick Picks (active track or fallback album with ambient blur tint, Hi-Res/format badges, and Play/Resume + Shuffle controls), `HoverCarouselContainer` (`ScrollViewReader` + hover `<` / `>` glass chevrons) across all 5 horizontal carousels, a 2-column `LazyVGrid` for Heavy Rotation, a wired `...` context `Menu` on `RecentTrackCell` (filtering manual playlists with `!$0.isSmart`), updated empty-state guidance, and `ThemeManager` accent styling. Enhanced `SearchView.swift` with `⌘F` (`Notification.Name.openSearch` via `ytsplayerApp.swift` and `ContentView.swift`) auto-focus, `40x40`/`36x36` artist/album/song thumbnails with format/Hi-Res mini badges and `.contextMenu`, tappable playlist navigation (`onSelectPlaylist`), and `HeroState.selectedArtist` routing. Verified all `38/38` unit tests pass (`** TEST SUCCEEDED **`) across `EQDSPTests` (5), `FolderRecursionTests` (1), `LibraryScannerTests` (9), `PlaybackDefaultsTests` (12), `PlaylistPortabilityTests` (3), `RingBufferTests` (5), and `SmartPlaylistTests` (3) via `xcodebuild test`.

**56. Online Artist Photos, Structured Details & Song/Album Artwork Fallback**
* **Status:** Completed
* **Details:** Added migration `v10_artist_enrichment` in `AppDatabase.swift` (`photoCachePath`, `bio`, `artistType`, `origin`, `activeYears`, `genres`, `photoSource`, `metadataUpdatedAt` on `ArtistRecord` and `ArtistViewModel`), unified 3-tier `artistArtworkFallbackSQL` (`artists.photoCachePath` → owned album cover → `tracks.artistId -> tracks.albumId` album cover fallback when an artist owns zero albums) across `fetchArtistsWithArtwork`, `fetchMostPlayedArtists`, `fetchRecentArtists`, `searchArtists`, and `fetchArtist(byId:)`, plus `firstTrackFilePath`, `fetchArtistsNeedingMetadataEnrichment`, `updateArtistMetadata`, and `clearArtistPhotoOverride`. Extended `ImageDownsampler.downsampleAndCache(..., filenamePrefix:)` to support `"artist_"` cache prefixes. Implemented keyless `ArtistMetadataService.swift` (Deezer portrait search rejecting placeholder URLs, rate-limited MusicBrainz WS/2 metadata, Wikipedia REST v1 + Wikidata/MediaWiki summary lookup with disambiguation filtering, and `ExtractFLACMetadata`/`AVURLAsset` embedded track artwork fallback) wired to `LibraryViewModel` / `SearchViewModel` via `.artistMetadataDidUpdate`. Updated `ArtistDetailView.swift` (instant `artist.id`-keyed state, metadata pills & genre chips, collapsible `"About"` biography card, and `...` menu for Refresh Online Info, Choose Custom Photo…, and Use Song Album Artwork), `DetailContentView.swift`, `ArtistsView.swift`, and `SettingsView.swift` (`autoFetchArtistMetadata` toggle + manual refresh). Registered new files in `YM Pro.xcodeproj` via `xcodegen generate`, updated `LibraryScannerTests.createAppSchema(in:)` to `AppDatabase.migrate(_:)`, added `ArtistMetadataTests.swift`, and verified all `46/46` unit tests pass (`** TEST SUCCEEDED **`) across `ArtistMetadataTests` (8), `EQDSPTests` (5), `FolderRecursionTests` (1), `LibraryScannerTests` (9), `PlaybackDefaultsTests` (12), `PlaylistPortabilityTests` (3), `RingBufferTests` (5), and `SmartPlaylistTests` (3) via `xcodebuild test`.



