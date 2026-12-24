# YM Pro — Bit-Perfect Audio Verification & Test Guide

This document collects every **objective** test you can run to prove whether YM Pro outputs unmodified, bit-identical PCM samples from a FLAC file — without relying on the Signal Path UI.

---

## Bit-Perfect Pipeline Summary

When **Bit-Perfect Mode** is enabled (`isBitPerfect == true`), **EQ** is off, **Crossfeed** is off, and **Downsampling** is `1:1`:

```
FLAC File (16-bit or 24-bit int PCM)
  └─▶ FLACDecoderWorker.c        scales by exact power-of-2: 1.0f / (1 << (bps - 1))
        └─▶ SPSCRingBuffer       lock-free float32 ring buffer (unmodified)
              └─▶ AudioDeviceRenderCallback.c
                    • softwareVolume forced to 1.0f
                    • trackReplayGain forced to 1.0f
                    • outputGain = 1.0f during steady playback
                    • EQ & Crossfeed skipped
                    └─▶ CoreAudio HAL IOProc ─▶ DAC
```

### Precision & Known Caveats
- **16-bit & 24-bit integer FLAC:** Mathematically **bit-exact** inside IEEE 754 `float32` (24-bit significand + sign bit = exact integer representation for every value in `[-2^23, 2^23 - 1]`). Scaling by an exact power of 2 only changes the exponent.
- **32-bit integer FLAC (rare):** Loses the bottom 8 bits when converted to `float32`. Not currently bit-exact.
- **Downsampling (`downsampleRatio > 1`):** Intentionally non-bit-perfect. Current implementation in `FLACDecoderWorker.c` decimates by dropping frames (`inIndex = i * ratio`) with no anti-aliasing filter.
- **Fixed in this update:** Previously, `trackReplayGain` was applied even when `isBitPerfect == true`, and `PlaybackViewModel` defaulted `replayGainMode` to `"album"`. Both are now fixed: `isBitPerfect == true` forces `replayGain = 1.0f` in `AudioDeviceRenderCallback.c`, `PlaybackViewModel` defaults `replayGainMode` to `"off"`, and Signal Path reports `Bypassed (Bit-Perfect)`.

---

## Test 1 — Automated Engine Unit Tests (`BitPerfectTests`)

Tests YM Pro's real C audio pipeline (`FLACDecoder_Create` → `FLACDecoder_Start` → `SPSCRingBuffer` → `AudioDevice_RenderCallback`) with zero external dependencies or hardware required.

### What it verifies
| Test | What it proves |
| --- | --- |
| `testFLAC16Bit44100RoundTripIsBitExact` | 2,048 deterministic stress frames (min/max, ±1, LSB patterns, PRNG) at 16-bit / 44.1 kHz pass through `FLACDecoderWorker` + `AudioDevice_RenderCallback` with **0-bit float & integer error**. |
| `testFLAC24Bit96000RoundTripIsBitExact` | Same stress suite at 24-bit / 96 kHz (`-8388608` to `+8388607`) with **0-bit float & integer error**. |
| `testBitPerfectBypassesReplayGainAndSoftwareVolume` | Even with `trackReplayGain` set to `-6 dB` and `softwareVolume` set to `0.35`, `isBitPerfect = true` produces **0-bit-error unmodified PCM**. |
| `testNonBitPerfectAppliesReplayGainAndSoftwareVolume` | When `isBitPerfect = false`, `softwareVolume` and `trackReplayGain` properly scale samples. |
| `testSignalPathReportsReplayGainBypassedInBitPerfectMode` | `SignalPathDetails` reports `Lossless · Bit-Perfect`, `Bypassed (Bit-Transparent)`, and `Bypassed (Bit-Perfect)` for ReplayGain. |

### How to run in Xcode
1. Open `YM Pro.xcodeproj`.
2. Press `⌘U` to run all tests, or open the **Test Navigator** (`⌘6`) and click the play button next to `BitPerfectTests`.

### How to run from Terminal
```bash
xcodebuild test \
  -project "YM Pro.xcodeproj" \
  -scheme "YM Pro" \
  -destination "platform=macOS" \
  -only-testing:"YM ProTests/BitPerfectTests"
```

---

## Test 2 — Virtual Loopback + Sample-by-Sample Null Test (Gold Standard Software Test)

Proves **both** YM Pro **and** macOS CoreAudio deliver every single bit untouched.

### Prerequisites
- [BlackHole 2ch](https://existential.audio/blackhole/) (`brew install blackhole-2ch`)
- `flac` and `ffmpeg` (`brew install flac ffmpeg`)

### Steps
1. **Generate deterministic 16-bit/44.1 kHz and 24-bit/96 kHz test FLACs:**
   ```bash
   python3 - <<'PY'
   import wave, struct, random
   random.seed(42)
   sr, frames = 96000, 96000 * 5  # 5 seconds @ 24-bit / 96 kHz
   data = bytearray()
   for i in range(frames):
       for ch in range(2):
           val = random.randint(-8388608, 8388607)
           data += val.to_bytes(3, "little", signed=True)
   with wave.open("test_24_96.wav", "wb") as w:
       w.setnchannels(2); w.setsampwidth(3); w.setframerate(sr); w.writeframes(data)
   PY
   flac --best -o test_24_96.flac test_24_96.wav
   ```
2. **Set BlackHole 2ch sample rate** in **Audio MIDI Setup** to match (`96,000 Hz`, `2 ch 24-bit Integer`, volume `0.0 dB` / 100%).
3. **Configure YM Pro:**
   - Output device: **BlackHole 2ch**
   - **Bit-Perfect:** ON
   - **Hog Mode:** ON
   - **EQ / Crossfeed:** OFF
   - **ReplayGain:** Off (also bypassed when Bit-Perfect is ON)
4. **Find BlackHole's AVFoundation audio index and start recording:**
   ```bash
   ffmpeg -f avfoundation -list_devices true -i ""
   # Replace :N with the BlackHole 2ch audio device index
   ffmpeg -f avfoundation -i ":N" -ar 96000 -c:a pcm_s24le -t 8 captured_24_96.wav
   ```
5. **Play `test_24_96.flac` in YM Pro** while `ffmpeg` is recording.
6. **Align & diff every integer sample (null test):**
   ```bash
   python3 - <<'PY'
   import wave

   def read_s24(path):
       with wave.open(path, "rb") as w:
           assert w.getnchannels() == 2 and w.getsampwidth() == 3
           raw = w.readframes(w.getnframes())
       return [int.from_bytes(raw[i:i+3], "little", signed=True) for i in range(0, len(raw), 3)]

   ref = read_s24("test_24_96.wav")
   cap = read_s24("captured_24_96.wav")

   # Find exact offset using a 64-sample signature from the middle of ref
   sig_pos = len(ref) // 2
   sig = ref[sig_pos:sig_pos + 64]
   start = None
   for i in range(0, len(cap) - len(ref) + 1, 2):
       if cap[i + sig_pos:i + sig_pos + 64] == sig:
           start = i
           break

   if start is None:
       print("FAIL: Reference signature not found (audio modified, resampled, or clipped).")
   else:
       mismatches = [(i, ref[i], cap[start + i]) for i in range(len(ref)) if ref[i] != cap[start + i]]
       if not mismatches:
           print(f"PASS: All {len(ref)} samples are 100% BIT-IDENTICAL (0-bit error, null = -inf dB).")
       else:
           print(f"FAIL: {len(mismatches)} mismatched samples. First 5:", mismatches[:5])
   PY
   ```
7. **Repeat at 16-bit / 44.1 kHz** (set `setsampwidth(2)` and `pcm_s16le`) and **48 kHz / 192 kHz**.

### How to verify your test itself catches bugs (negative control)
Repeat step 4–6 with **Bit-Perfect OFF** and software volume at `99%` (or EQ preamp `-1 dB`): the script **must report `FAIL`**.

---

## Test 3 — Physical USB DAC "All-or-Nothing" Hardware Test

Virtual loopback cannot test your physical USB DAC driver or macOS hardware volume scaling. Use one of these:

1. **DTS-in-WAV / DTS-in-FLAC (16-bit / 44.1 kHz):**
   - Play a raw DTS-encoded stereo PCM FLAC out through YM Pro → optical/coax/HDMI → DTS-capable AVR or decoder.
   - **Pass:** AVR locks onto **DTS** and plays clean music.
   - **Fail:** Pure white noise/static (even a **1-LSB change**, 99% volume, macOS mixer, ReplayGain, or resampling destroys the DTS sync frame).
2. **HDCD-flagged FLAC:**
   - Play an HDCD-encoded 16-bit / 44.1 kHz FLAC to an HDCD-capable DAC.
   - **Pass:** HDCD indicator lights up (requires exact LSB preservation).
3. **S/PDIF Digital Loopback (if available):**
   - Route USB-to-optical adapter output back into an optical input recorder and run the exact same sample-by-sample diff script from Test 2.

---

## Test 4 — Quick Hardware & Isolation Checklist

Run this whenever testing a new DAC or macOS update:

- [ ] **Hardware Sample Rate Switching:** Queue `44.1 → 96 → 192 → 48 → 44.1 kHz` tracks back-to-back. Confirm the DAC's display or LED locks onto each exact native rate.
- [ ] **Hog Mode Exclusivity:** While playing in YM Pro with **Hog Mode ON**, play a YouTube video and run `afplay /System/Library/Sounds/Glass.aiff` in Terminal. **Pass:** Neither sound leaks into the DAC.
- [ ] **macOS Unity Volume Check:** Open **Audio MIDI Setup**, select the DAC, and verify master/channel volume is at `0.0 dB` (`1.000`). Even slight attenuation destroys bit-perfection.
- [ ] **ReplayGain Tag Check:** Play a FLAC containing `REPLAYGAIN_TRACK_GAIN=-8.00 dB` with **ReplayGain = Track** while toggling **Bit-Perfect**:
  - `Bit-Perfect ON` → volume must stay at **100% (unchanged)** and Signal Path shows `Bypassed (Bit-Perfect)`.
  - `Bit-Perfect OFF` → volume drops by **~8 dB** and Signal Path shows `Enhanced (32-Bit DSP)`.
- [ ] **Gapless Transition Check:** Play two consecutive same-rate FLAC tracks (`44.1 kHz`) that share a continuous tone or drum loop; verify no click, pop, or dropped samples at the boundary.
