# YM Pro — Future Roadmap

Active backlog of unshipped features and improvements. Completed work lives in [changes_done.md](changes_done.md).

---

## High Priority (Next Release Candidates)

- **Per-Output Auto-EQ Lock:** Automatically apply saved EQ profiles when switching between speakers, Bluetooth headphones, and wired DACs.
- **Sleep Timer & Transport Shortcuts:** Fade-out sleep timer (`15m`, `30m`, `60m`, end of track) and responsive keyboard shortcuts (`Space`, `←`/`→` seek).
- **Gapless Scrubbing State Machine:** Harden playback/HAL state transitions so seeking right across track boundaries never stalls.
- **Batch Metadata & Artwork Editor:** Edit Artist, Album, Album Artist, Year, Genre, and cover art across multiple selected tracks or full albums.
- **Last.fm & ListenBrainz Scrobbling:** Background scrobbling and now-playing updates for listening history tracking.

---

## Audio Engine & DSP

- **64-Bit Parametric EQ Upgrade:** Arbitrary filter bands (`Peak`, `Low/High Shelf`, `HPF`, `LPF`, `Bandpass`, `Notch`) with an interactive frequency-response curve.
- **ReplayGain Scanner & Tag Writer:** Calculate track/album loudness in C/C++ and write `REPLAYGAIN_*` tags back to audio files.
- **Audiophile Upsampling (`SoXR` / CoreAudio):** Optional high-precision DSP upsampling before sending PCM output to external DACs.
- **DSD / DoP Playback:** Native `.dsf` decoding and DSD-over-PCM output for supported DAC hardware.

---

## Ecosystem, Casting & Portability

- **Local Wi-Fi Remote Control:** Lightweight web UI or iOS/iPadOS companion to browse the queue and control headless Mac mini playback from the couch.
- **AirPlay 2 & DLNA Casting:** Stream playback to networked AV receivers, smart TVs, and HomePods.
- **Built-in Format Converter:** Batch-export FLAC libraries to ALAC, MP3, or AAC.
- **Homebrew Cask & Update Distribution:** Ship notarized GitHub releases via `brew install --cask ym-pro`.

---

## Long-Term Exploration

- **Home Assistant / Music Assistant Integration:** Local provider/API control for smart-home setups.
- **External API Integrations:** Evaluate non-DRM streaming providers (e.g., Qobuz / Tidal) alongside the local library.
- **Cross-Platform Ports:** Evaluate Windows / Linux builds based on community demand.
