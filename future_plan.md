# YM Pro — Future Roadmap

Active backlog of unshipped features and improvements. Completed work lives in [changes_done.md](changes_done.md).

---

## High Priority (Next Release Candidates — v2.3.3+)

- **Direct GitHub Release (`YM Pro Direct`) & Homebrew Cask:** Publish notarized `.dmg` builds on GitHub Releases alongside the Mac App Store release and distribute via `brew install --cask ym-pro`.
- **Sleep Timer & Transport Shortcuts:** Fade-out sleep timer (`15m`, `30m`, `60m`, end of track) and responsive keyboard shortcuts (`Space`, `←`/`→` seek).
- **Gapless Scrubbing State Machine:** Harden playback/HAL state transitions so seeking right across track boundaries never stalls.
- **Batch Metadata & Artwork Editor:** Edit Artist, Album, Album Artist, Year, Genre, and cover art across multiple selected tracks or full albums.
- **Last.fm & ListenBrainz Scrobbling:** Background scrobbling and now-playing updates for listening history tracking.

*(Completed in v2.3.3: Light Mode Contrast Fix, Open Main Window from Menu Bar, Remote Sleep Behavior Clarification, Configurable DAC Sample-Rate Pre-Roll Delay, Per-Output Auto-EQ Lock.)*

---

## Audio Engine & DSP

- **64-Bit Parametric EQ Upgrade:** Arbitrary filter bands (`Peak`, `Low/High Shelf`, `HPF`, `LPF`, `Bandpass`, `Notch`) with an interactive frequency-response curve.
- **ReplayGain Scanner & Tag Writer:** Calculate track/album loudness in C/C++ and write `REPLAYGAIN_*` tags back to audio files.
- **Audiophile Upsampling (`SoXR` / CoreAudio):** Optional high-precision DSP upsampling before sending PCM output to external DACs.
- **DSD / DoP Playback:** Native `.dsf` decoding and DSD-over-PCM output for supported DAC hardware.

---

## Ecosystem, Casting & Portability

- **Plex / Jellyfin / Subsonic Integration:** Stream raw lossless audio directly from self-hosted music servers into the CoreAudio HAL pipeline *(requested on r/MacStack)*.
- **AirPlay 2 & DLNA Casting:** Stream playback to networked AV receivers, smart TVs, and HomePods.
- **Built-in Format Converter:** Batch-export FLAC libraries to ALAC, MP3, or AAC.
- **Standalone iOS / Android Companion:** Native mobile remote/player companion building on the shipped v2.3.2 Wi-Fi Browser Remote.

---

## Long-Term Exploration

- **Home Assistant / Music Assistant Integration:** Local provider/API control for smart-home setups.
- **External API Integrations:** Evaluate non-DRM streaming providers (e.g., Qobuz / Tidal) alongside the local library.
- **Cross-Platform Ports:** Evaluate Windows / Linux builds based on community demand.

---

## Spatial Audio & Multichannel (Deferred)

*(Shipped in v2.3.3: HDMI/external 5.1/7.1 discrete LPCM output, Dry Studio zero-reverb binaural HRTF mode, and opt-in experimental Apple Atmos `AVPlayer` system route.)*

- **Custom SOFA HRTF (MIT / App Store-safe):** Evaluate a permissive/MIT-licensed SOFA reader (avoiding copyleft dependencies) for user-supplied HRTF datasets beyond Apple's generic `AUSpatialMixer` HRTF.
- **7.1.4 Atmos JOC Height Decoding (MIT / App Store-safe):** Evaluate MIT-compatible Atmos Joint Object Coding decoding (note: verify licensing/App Store constraints before adopting libraries such as `Cavern`).
- **HDMI Raw Bitstream Passthrough:** Compressed AC-3/E-AC-3/TrueHD IEC 61937 bitstream passthrough over HDMI to AV receivers (separate from shipped discrete LPCM).
- **Personalized HRTF + Head Tracking Entitlements:** Opt into Apple's Personalized Spatial Audio profile and AirPods head-tracking APIs once entitlements are configured.
- **Automatic LUFS / `dialnorm` Loudness Matching:** Automatically compensate loudness differences between Dolby/multichannel masters and stereo tracks using `dialnorm` metadata and integrated LUFS.
- **Optional 10-Band EQ Post-Spatial:** Route stereo binaural output through YM Pro's 10-band equalizer stage when explicitly requested by the user.
