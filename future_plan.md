# YM Pro — Future Roadmap

Active backlog of unshipped features and improvements. Completed work lives in [changes_done.md](changes_done.md).

---

## High Priority (Next Release Candidates — v2.3.3+)

- **Light Mode Contrast Fix:** Fix adaptive text, card, and button contrast in Light Mode so labels don't render dark-on-dark over the ambient background *(reported on r/MacStack)*.
- **Open Main Window from Menu Bar:** Add an "Open YM Pro" / bring-to-front button inside the `MenuBarExtra` popover so users can focus the main window directly from the menu bar without going to the Dock *(reported on r/MacStack)*.
- **Clarify Remote Sleep Behavior in Setup UI:** Add a short helper note under the `Keep Mac Awake` toggle in `Settings -> Remote` explaining that it prevents idle sleep while active, whereas manually sleeping or closing a MacBook lid pauses the remote until wake *(suggested on r/macapps)*.
- **Configurable DAC Sample-Rate Pre-Roll Delay:** Optional brief post-lock silence pre-roll after switching `kAudioDevicePropertyNominalSampleRate` so USB DACs with slow analog un-mute relays don't clip the first beat *(requested on r/macapps)*.
- **Direct GitHub Release (`YM Pro Direct`) & Homebrew Cask:** Publish notarized `.dmg` builds on GitHub Releases alongside the Mac App Store release and distribute via `brew install --cask ym-pro`.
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

- **Plex / Jellyfin / Subsonic Integration:** Stream raw lossless audio directly from self-hosted music servers into the CoreAudio HAL pipeline *(requested on r/MacStack)*.
- **AirPlay 2 & DLNA Casting:** Stream playback to networked AV receivers, smart TVs, and HomePods.
- **Built-in Format Converter:** Batch-export FLAC libraries to ALAC, MP3, or AAC.
- **Standalone iOS / Android Companion:** Native mobile remote/player companion building on the shipped v2.3.2 Wi-Fi Browser Remote.

---

## Long-Term Exploration

- **Home Assistant / Music Assistant Integration:** Local provider/API control for smart-home setups.
- **External API Integrations:** Evaluate non-DRM streaming providers (e.g., Qobuz / Tidal) alongside the local library.
- **Cross-Platform Ports:** Evaluate Windows / Linux builds based on community demand.
