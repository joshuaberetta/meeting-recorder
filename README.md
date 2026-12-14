# meeting-recorder

Record any meeting on macOS — Zoom, Teams, Meet, a browser call, anything — with one command.
Captures **what you hear** (system audio) and **what you say** (mic) as separate tracks, mixes
them into a single `.m4a`, and optionally transcribes it locally with
[whisper.cpp](https://github.com/ggml-org/whisper.cpp), labelling who said what.

No virtual audio drivers (BlackHole etc.), no per-call setup, no cloud.

```
 OUT ▁▂▅▇▆▃▁▂▅▆▇▅▃▁▁▂▃▅▆▇▅▃▂▁▂▅▆▇▆▅▃▂▁   -14 dB
     ↳ Headphones · all system audio is recorded
 MIC ▁▂▁▃▅▄▂▁▁▁▃▅▆▄▂▁▁▁▂▁▁▂▃▅▄▂▁▁▁▂▃▅   -31 dB
     ↳ MacBook Air Microphone
 ● REC 00:03:12   m mic · x mute · o output · b bookmark · q stop

 Live subtitles
 Them: So basically what we are doing is making layers of different data sets.
 You: Makes sense — can you share the slides afterwards?
```

## Features

- **System audio + mic** via ScreenCaptureKit — works with headphones, any output device, any app
- **Live TUI**: scrolling level meters for both sides, active devices, silence warnings
- **Switch mic / output mid-call** (`m` / `o`), **mute** your mic (`x`), drop **bookmarks** with notes (`b`)
- **Mute follows your call**: muting in Zoom, Teams or Google Meet mutes your track too, and a
  chime + banner warns you if you start talking while muted
- **Live subtitles** (`-l`) via a local `whisper-server`
- **Transcripts** (`-t`) with `You` / `Them` labels from the separate tracks, echo removal,
  bookmarks inline, and custom vocabulary hints
- **Optional speaker separation** (`-S`) of remote participants into `Them 1`, `Them 2`, …
- **Noise reduction** on your mic track (on by default)
- **Crash-safe**: raw audio is kept until the final files are written; `--recover` finishes interrupted sessions
- **Bluetooth dropout handling**: falls back to the built-in mic and switches back when your headset returns

## Requirements

- macOS 15 or later (Apple silicon recommended)
- Xcode Command Line Tools (`xcode-select --install`) for `swiftc`
- [ffmpeg](https://ffmpeg.org): `brew install ffmpeg`
- For transcription / subtitles: `brew install whisper.cpp`
- For speaker separation (optional): [uv](https://github.com/astral-sh/uv) (`brew install uv`)

## Install

```bash
git clone https://github.com/joshuaberetta/meeting-recorder.git ~/code/meeting-recorder
ln -s ~/code/meeting-recorder/record-meeting /usr/local/bin/rec   # or add an alias
```

The Swift capture helper compiles automatically on first run (and whenever `capture.swift` changes).

**Permissions:** on first run macOS asks your terminal app for
**Screen & System Audio Recording** and **Microphone** access
(System Settings → Privacy & Security). Grant both and restart the terminal.
For mute sync, also allow **Accessibility** for the terminal (it's used to read the meeting app's
mute button). Check what it sees with `.build/meeting-capture --probe-mute` during a call.

## Usage

```bash
rec standup            # record; Ctrl-C or q to stop
rec -t standup         # …then transcribe
rec -lt standup        # live subtitles while recording + final transcript
rec -t -s 3 standup    # transcript with 3 remote speakers separated
```

Output goes to `~/Recordings/Meetings/` (override with `MEETING_RECORDINGS_DIR`):

| File | What |
|---|---|
| `2026-01-14_0930_standup.m4a` | mixed recording |
| `….txt` | transcript (`-t`) |
| `….live.txt` | live subtitle log (`-l`) |
| `….system.m4a` / `….mic.m4a` | separate tracks (`-k`) |
| `….bookmarks.txt` | bookmarks, when not transcribing |

### Options

| Flag | |
|---|---|
| `-k` | also keep the separate system / mic tracks |
| `-t` | transcribe after recording |
| `-l` | live subtitles while recording |
| `-m` | start with the mic muted |
| `-M` | don't sync mute with Zoom / Teams / Meet |
| `-N` | disable mic noise reduction |
| `-S` | with `-t`: separate remote speakers (slow, roughly real time) |
| `-s N` | like `-S` with a known number of remote speakers |
| `--recover` | finish recordings interrupted by a crash or kill |
| `--setup-diarization` | install the speaker-separation add-on |

### Keys while recording

| Key | |
|---|---|
| `m` | pick microphone (↑/↓, Enter, 1–9, Esc) — remembered for next time |
| `o` | pick output device (sets the system default) |
| `x` | mute / unmute your mic (your track records silence, timeline stays aligned) |
| `s` | turn mute sync with the meeting app on / off |
| `b` | bookmark this moment, optionally type a note |
| `q` / Ctrl-C | stop and save |

### Transcript example

```
Bookmarks:
  [00:12:03] action item for me

[00:00:00] Them: Can everyone see the slides?

[00:00:04] You: Yes, looks good.

[00:12:03] ★ Bookmark: action item for me
```

## Configuration

| | |
|---|---|
| `~/.config/meeting-recorder/vocab.txt` | names / jargon whisper should spell correctly, one per line (`#` comments) |
| `WHISPER_LANG` | `auto` (default), `en`, `es`, … |
| `WHISPER_MODEL` | final transcription model, default `large-v3-turbo-q5_0` |
| `WHISPER_LIVE_MODEL` | live subtitle model, default `small-q5_1` |
| `WHISPER_MODELS_DIR` | default `~/.local/share/whisper-models` (models download on first use) |
| `MEETING_DENOISE_MODEL` | path to an RNNoise `.rnnn` model to use instead of the FFT denoiser |

## How it works

- `capture.swift` — ScreenCaptureKit stream with system audio + microphone. Writes each side to
  its own CAF file, padding gaps with silence so both stay on the same timeline. Draws the TUI,
  handles device switching, and (with `-l`) cuts speech chunks at pauses and posts them to
  `whisper-server`.
- `record-meeting` — wrapper: session management, ffmpeg mixing / denoising, whisper.cpp
  transcription, recovery.
- `transcript.py` — merges the two whisper outputs, removes mic lines that are just the meeting
  audio leaking in, inserts bookmarks, applies speaker labels.
- `diarize.py` — optional speaker diarization with [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)
  (pyannote segmentation + speaker embeddings), run in its own venv.

## Notes

- Recording people may require their consent where you live — tell participants.
- Output selection changes the macOS default output; apps set to a specific speaker won't follow,
  but all system audio is captured regardless of the output device.
- Everything runs locally; nothing is uploaded.
