# meeting-recorder

Record any meeting on macOS — Zoom, Teams, Meet, a browser call, anything — with one command.
Captures **what you hear** (system audio) and **what you say** (mic) as separate tracks, mixes
them into a single `.m4a`, and optionally transcribes it locally with
[whisper.cpp](https://github.com/ggml-org/whisper.cpp) — NVIDIA Parakeet v3 by default, Whisper
optionally — labelling who said what.

No virtual audio drivers (BlackHole etc.), no per-call setup, no cloud.

It comes two ways: **Meeting Recorder.app**, a normal Mac window for people who'd rather not touch
the Terminal, and the `rec` command with a terminal UI. Both do the same things and save the same files.

![Meeting Recorder during a call: level meters, live subtitles, the current topic and decisions, and Ask Claude](docs/screenshots/recording.png)

| Start a recording | Read and replay it afterwards |
|---|---|
| ![Choosing online call, in person or notes, and what to switch on](docs/screenshots/setup.png) | ![A saved recording: player and transcript with clickable timestamps](docs/screenshots/library.png) |

**[Download Meeting Recorder for Mac](https://github.com/joshuaberetta/meeting-recorder/releases/latest)**, then follow
the [install guide](docs/INSTALL.md): about 10 minutes, once. It walks through everything, including
the one-time "Open Anyway" step macOS asks for with apps from outside the App Store.

## The app

- **Pick what you're recording**: an online call (Zoom, Teams, Meet, anything), an in-person meeting
  around one mic, or notes to yourself. Then switch on what you want: live subtitles, topics and
  decisions, Ask Claude, a transcript afterwards, telling speakers apart.
- **While recording**: level meters for the meeting and your mic, so you can see both are coming
  through; mic and speaker pickers; Mute, Bookmark, and Stop and save. Subtitles scroll by and can
  be searched. The topics panel shows what's being discussed and what was decided, and you can ask
  Claude about the meeting so far. A banner warns you if you talk while muted, if your mic goes
  silent, or if the meeting audio stops.
- **Afterwards**: every recording is in the sidebar. Play it back, read the transcript, subtitles,
  topics and questions, and click any time in the transcript to hear that moment.
- **Import a file**: transcribe a recording you already have (Voice Memos, a Zoom or phone
  recording, any audio or video file). Click **Import a file…**, press ⇧⌘I, or drop files on the
  window; save it as a meeting or a note, optionally with speakers told apart.
- **Notices calls**: when Zoom, Teams, Webex, Slack, FaceTime or a browser starts using the mic,
  a notification offers to record it, and when the call app lets go of the mic it offers to stop
  and save. Switch it off, or turn on Open at login, in Settings. (Idea and approach from
  [Wemmick](https://github.com/JonathanGarro/wemmick); see [docs/ideas-from-wemmick.md](docs/ideas-from-wemmick.md).)
- A red dot in the menu bar while it records, with Mute, Bookmark and Stop.
- Keyboard: ⌘R start, ⌘. stop, ⇧⌘M mute, ⌘B bookmark, ⌘L ask Claude, ⌥⌘F search the subtitles, ⇧⌘I import audio files.
- **Settings** (⌘,): your Claude API key (kept in the macOS keychain), which Claude models to use,
  the transcription engine, and spelling fixes for names and jargon.

With a checkout of this repo, `record-meeting --app` builds the app into `~/Applications` and opens
it, running the scripts from the checkout (rebuilt whenever `gui.swift` changes).

## The command line

```
 OUT ▁▂▅▇▆▃▁▂▅▆▇▅▃▁▁▂▃▅▆▇▅▃▂▁▂▅▆▇▆▅▃▂▁   -14 dB
     ↳ Headphones · all system audio is recorded
 MIC ▁▂▁▃▅▄▂▁▁▁▃▅▆▄▂▁▁▁▂▁▁▂▃▅▄▂▁▁▁▂▃▅   -31 dB
     ↳ MacBook Air Microphone
 ● REC 00:03:12   m mic · x mute · o output · b bookmark · t topics · q stop

 Now    Hosting budget and AWS costs · 8s ago
 Decided ✓ Keep the React migration on the Q2 plan
         ✓ Move staging to a smaller instance
 Themes Form builder migration to React  ·  Q2 deadline  ·  AWS cost increase

 Live subtitles
 Them: So basically what we are doing is making layers of different data sets.
 You: Makes sense — can you share the slides afterwards?
```

## Features

- **System audio + mic** via ScreenCaptureKit — works with headphones, any output device, any app
- **Live TUI**: scrolling level meters for both sides, active devices, silence warnings; the meters
  stay pinned at the top however much is below them (rows are cut to the terminal width, never wrapped)
- **Switch mic / output mid-call** (`m` / `o`), **mute** your mic (`x`), drop **bookmarks** with notes (`b`)
- **Mute follows your call**: muting in Zoom, Teams or Google Meet mutes your track too, and a
  chime + banner warns you if you start talking while muted
- **Live subtitles** (`-l`) with Parakeet running locally (~0.2 s per chunk); scroll back and
  search the whole meeting like in `less` (↑/↓, PgUp/PgDn, `/`, `n`/`N`)
- **Live topics** (`-T`): the current topic and the meeting's key themes, updated from the subtitles
  every ~20 s by Claude Haiku or Sonnet (on Amazon Bedrock with your AWS login, or with an Anthropic
  API key) or a local model
- **Ask Claude** (`-a`): press `a` during the meeting and ask about it ("what did they say about
  the budget?", "action items so far?"); Claude Sonnet 5.5 answers from the subtitles so far
- **Transcripts** (`-t`) with `You` / `Them` labels from the separate tracks, echo removal,
  bookmarks inline, filler words (um, uh) removed, and custom spelling fixes
- **Notes mode** (`-n`): dictate to your Mac — mic only, transcribed, no speaker labels
- **Optional speaker separation** (`-S`) of remote participants into `Them 1`, `Them 2`, …
- **Noise reduction** on your mic track (on by default)
- **Crash-safe**: raw audio is kept until the final files are written; `--recover` finishes interrupted sessions
- **Bluetooth dropout handling**: falls back to the built-in mic and switches back when your headset returns

## Requirements

- macOS 15 or later (Apple silicon recommended)
- Xcode Command Line Tools (`xcode-select --install`) for `swiftc`
- [ffmpeg](https://ffmpeg.org): `brew install ffmpeg`
- For transcription / subtitles: `brew install whisper.cpp`
- For live topics with Claude: [uv](https://github.com/astral-sh/uv), plus AWS credentials with
  Bedrock access (e.g. `aws sso login`) or, with `TOPICS_ENGINE=anthropic`, an `ANTHROPIC_API_KEY`;
  with `TOPICS_ENGINE=local`: `brew install llama.cpp`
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
rec -Tt standup        # live subtitles + current topic / key themes + transcript
rec -Tat standup       # …and ask Claude questions about the meeting (a)
rec -t -s 3 standup    # transcript with 3 remote speakers separated
rec -lt -S standup     # live subtitles label remote speakers (Them 1, Them 2, …) too
rec -pl offsite        # in-person meeting: room mic, Speaker 1 / 2 / … live and in the transcript
rec -n                 # personal notes: just you, talking to your Mac
rec -ln ideas          # …with live subtitles
rec -h                 # main flags and usage (--help for everything)
```

Output goes to `~/Recordings/Meetings/` (override with `MEETING_RECORDINGS_DIR`):

| File | What |
|---|---|
| `2026-01-14_0930_standup.m4a` | mixed recording |
| `….txt` | transcript (`-t`) |
| `….live.txt` | live subtitle log (`-l`) |
| `….topics.txt` | key themes, decisions + a timeline of topic changes (`-T`) |
| `….system.m4a` / `….mic.m4a` | separate tracks (`-k`) |
| `….bookmarks.txt` | bookmarks, when not transcribing |

Notes (`-n`) go to `~/Recordings/Notes/` instead (override with `MEETING_NOTES_DIR`) as
`<date>_<time>_notes.m4a` + `.txt`. Only the mic is recorded, so music or videos playing on the
Mac don't end up in the transcript, and lines come out without a `You:` label.

### In-person meetings

`-p` is for a meeting around a table with this Mac's mic (or one USB / conference mic) picking up
everyone. Only the mic is recorded and there's no You / Them split, since everyone is on the same
track. Instead, voices are told apart: the transcript says `Speaker 1`, `Speaker 2`, …, and with
`-l` the live subtitles do too. This needs the speaker-separation add-on
(`record-meeting --setup-diarization`). Pass `-s N` if you know how many people are there; it's more
accurate. `-T` and `-a` work as usual.

Two notes on getting good results:
- Put the mic in the middle of the table. The built-in MacBook mic is fine for a small room, but
  people more than 2–3 m away come through quiet and get misheard. An omnidirectional USB
  conference mic helps a lot.
- Live labels are matched one speech chunk at a time, so they're rougher than the final
  transcript: two people talking in one chunk get one label, and a voice can get a second number
  early in the meeting. The transcript is diarized again over the whole recording when you stop.

### Importing recordings you already have

`record-meeting --import file...` transcribes existing audio or video files (anything ffmpeg reads:
`.m4a`, `.mp3`, `.wav`, a Zoom `.mp4`, …) into the same `<date>_<time>_<name>.m4a` + `.txt` as a
recording made here, so they show up in the app too. The date is the file's recording date if it
has one, otherwise its modification date; the name is the file's name unless you pass `-o name`.
Everyone is on one track, so it's transcribed like an in-person meeting: without labels, or with
`Speaker 1`, `Speaker 2`, … if you pass `-S` (or `-s N`). `-n` saves it as a note instead, and `-r`
turns on noise reduction (off by default for imports). The original file isn't touched.

```sh
record-meeting --import ~/Downloads/client-kickoff.mp4
record-meeting --import -s 3 -o offsite ~/Desktop/"New Recording 12.m4a"
record-meeting --import -n *.m4a
```

### Options

| Flag | |
|---|---|
| `-n` | notes mode: mic only, always transcribed, no labels, no mute sync, saved to `~/Recordings/Notes` |
| `-p` | in-person meeting: room mic only, transcribed with `Speaker 1`, `Speaker 2`, … (also live with `-l`); `-s N` if you know how many |
| `-k` | also keep the separate system / mic tracks |
| `-t` | transcribe after recording |
| `-l` | live subtitles while recording |
| `-T` | live topics: current topic, decisions + key themes in the TUI (implies `-l`) |
| `-a` | ask Claude about the meeting while recording: press `a` (implies `-l`) |
| `-m` | start with the mic muted |
| `-M` | don't sync mute with Zoom / Teams / Meet |
| `-N` | disable mic noise reduction |
| `-S` | separate remote speakers: in the transcript with `-t` (slow, roughly real time), and in the live subtitles with `-l` |
| `-s N` | like `-S` with a known number of remote speakers |
| `--import file...` | transcribe existing audio / video files (`-n`, `-S`, `-s N`, `-r`, `-o name`; see above) |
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
| `r` | restart audio capture without stopping the recording (if the meeting audio cuts out); a second or two is lost, the timeline stays aligned. Usually not needed: a watchdog does this automatically (see How it works) |
| `t` | show / hide the topics panel (`-T`) |
| `a` | ask Claude a question about the meeting so far (`-a`); Esc closes the answer |
| ↑/↓ `j`/`k`, PgUp/PgDn `space`, `g`/`G` | scroll back through the subtitles (`-l`); the view pauses while you read, `G` or Esc goes back to live |
| `/` then text, Enter | search the subtitles (newest match first, highlighted); `n` older match, `N` newer, Esc clears |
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
| `~/.config/meeting-recorder/vocab.txt` | names / jargon to spell correctly: `Term` per line (close misspellings are fixed), or `Term: misheard, variants` |
| `TRANSCRIBE_ENGINE` | `parakeet` (default) or `whisper` |
| `LIVE_ENGINE` | `parakeet` (default) or `whisper` |
| `PARAKEET_MODEL` | default `parakeet-tdt-0.6b-v3-q8_0` |
| `KEEP_FILLERS=1` | keep um / uh in transcripts |
| `WHISPER_USE_VOCAB=1` | with the whisper engine, also pass vocab.txt as a prompt (can cause hallucinations) |
| `WHISPER_LANG` | `auto` (default), `en`, `es`, … (whisper engine) |
| `WHISPER_MODEL` | final transcription model, default `large-v3-turbo-q5_0` |
| `WHISPER_LIVE_MODEL` | live subtitle model, default `small-q5_1` |
| `WHISPER_MODELS_DIR` | where all models live, default `~/.local/share/whisper-models` (downloaded on first use) |
| `TOPICS_ENGINE` | `bedrock` (default; Claude on Bedrock with your AWS credentials — `AWS_PROFILE`, `AWS_REGION`), `anthropic` (Claude API with `ANTHROPIC_API_KEY`) or `local` |
| `TOPICS_MODEL` | `haiku` (default), `sonnet`, or a model id |
| `TOPICS_LOCAL_MODEL` | local engine: a `.gguf` path or Hugging Face repo, default `ggml-org/gemma-3-1b-it-GGUF` |
| `TOPICS_INTERVAL` | seconds between topic updates, default 20 (45 for local) |
| `MEETING_PARALLEL=0` | transcribe one track at a time. By default both tracks are transcribed at once, with speaker separation running alongside; switch that off on a Mac that's short on memory |
| `MEETING_THREADS` | threads for speaker separation (default: one per performance core, up to 8) |
| `MEETING_DENOISE_MODEL` | path to an RNNoise `.rnnn` model to use instead of the FFT denoiser |

## Engines

**Parakeet TDT 0.6B v3** (default) — English + 24 other European languages (incl. Spanish,
French, German, Portuguese, Italian). On a 19-min meeting on an M2 it took ~39 s vs ~94 s for
Whisper large-v3-turbo, didn't hallucinate, and didn't drop quiet stretches. Live subtitles take
~0.2 s per chunk.

**Whisper large-v3-turbo** (`TRANSCRIBE_ENGINE=whisper`) — any language. Slower, and prone to
inventing text (e.g. fake speaker names), especially when given a prompt.

## Live topics

`-T` adds a panel above the live subtitles with what's being discussed **now**, the **decisions**
made so far (the latest three; the rest are in the topics file) and the meeting's **key themes**. Every ~20 s, when there's new speech, the subtitles go to a model together
with its previous answer, so themes keep their wording and the topic only changes when the
conversation moves on. Press `t` to hide the panel. When you stop, `<name>.topics.txt` gets the
final themes, the decisions with when they were first picked up, and a timestamped timeline of
topic changes, which works as a rough agenda:

```
Themes:
  - Form builder migration to React
  - Skip logic editor complexity
  - Hosting cost increase

Decisions:
  [00:00:58] Keep the React migration on the Q2 plan
  [00:01:40] Move staging to a smaller instance

Topics:
[00:00:12] Form builder migration to React
[00:00:31] Skip logic editor edge cases
[00:01:02] AWS hosting costs doubling
```

Pick where the model runs with `TOPICS_ENGINE`:

| Engine | Setup | Notes |
|---|---|---|
| `bedrock` (default) | AWS credentials with Bedrock access: `aws sso login`, `AWS_PROFILE`, `AWS_REGION` (default `us-east-1`) | Claude Haiku 5.5 by default, `TOPICS_MODEL=sonnet` for Sonnet 5.5 |
| `anthropic` | `ANTHROPIC_API_KEY` (or `ant auth login`) | Same models via the Claude API; Sonnet falls back to another model if it declines a request |
| `local` | `brew install llama.cpp`; `TOPICS_LOCAL_MODEL` = a `.gguf` path or Hugging Face repo | Nothing leaves the Mac. Default `ggml-org/gemma-3-1b-it-GGUF` (~1 GB RAM, downloaded on first use) |

```bash
rec -T standup                                    # Claude Haiku on Bedrock
TOPICS_MODEL=sonnet rec -T standup                # Sonnet on Bedrock
TOPICS_ENGINE=anthropic rec -T standup            # Claude API key
TOPICS_ENGINE=local TOPICS_LOCAL_MODEL=~/models/some-model.gguf rec -T standup
```

Problems (expired SSO login, missing API key, model still loading) show up in the panel; the
recording and subtitles carry on regardless. The sidecar's log is `topics.log` in the session dir
while recording.

## Ask Claude

With `-a`, press `a`, type a question and hit Enter. Claude Sonnet 5.5 answers from the live
subtitles so far, streaming the answer into a panel above them. It remembers your earlier
questions, so follow-ups like "and who owns that?" work. Ask again with `a`; Esc closes the panel.
When you stop, the questions and answers are saved as `<name>.ask.txt`, each stamped with how far
into the meeting it was asked.

It uses the same setup as live topics: `ASK_ENGINE` is `bedrock` or `anthropic` and defaults to
`TOPICS_ENGINE` (the `local` engine isn't supported for this; it falls back to Bedrock).
`ASK_MODEL=haiku` is faster and cheaper. Each question sends the whole transcript so far. The log
is `ask.log` in the session dir while recording.

## How it works

- `capture.swift` — ScreenCaptureKit stream with system audio + microphone. Writes each side to
  its own CAF file, padding gaps with silence so both stay on the same timeline. Draws the TUI,
  handles device switching, mute sync, and (with `-l`) cuts speech chunks at pauses and streams
  them to the Parakeet worker (or `whisper-server`).
  A watchdog on its own thread checks every second that capture is real and restarts the stream
  (keeping the files) when it isn't: a source stops delivering audio for 3 s, the mic delivers
  pure digital silence while not muted, or the meeting audio is playing but the system track is
  silent. That last case was the cause of the cut-offs on 17 Dec. ScreenCaptureKit kept
  delivering silent buffers and didn't report an error, so the watchdog confirms it against a
  separate Core Audio tap of the output, used only to measure whether sound is playing. The OUT
  line shows `watchdog ✓` once the tap is working. Restarts back off (30 s, 60 s, then every
  2 min) if they don't help, and each one goes to `capture.log`.
  `meeting-capture --probe-tap` checks that the tap hears what's playing.
- `parakeet-worker.c` — small front-end for whisper.cpp's `libparakeet`: `batch` transcribes the
  speech regions found by Silero VAD into sentence-level timestamps; `serve` keeps the model loaded
  for live subtitles. Compiled automatically on first use.
- `record-meeting` — wrapper: session management, ffmpeg mixing / denoising, transcription, recovery.
  After a call, both tracks are transcribed at the same time and speaker separation runs alongside
  them, so the wait is about as long as the slowest of the three, not their sum.
- `gui.swift` — the Mac app (SwiftUI, in kobo.ngo's design language). It runs `record-meeting` with
  `MEETING_CONTROL=1`. The capture helper then skips the TUI, writes its state to `status.json` in the
  session dir ten times a second, and takes commands (`mute`, `mic <id>`, `bookmark`, `stop`, …) on
  stdin. The app reads subtitles, topics and answers from the same files the TUI does. Closing the
  app mid-recording stops and saves. A release build (`record-meeting --release 0.1` makes
  `dist/MeetingRecorder-0.1.dmg`) carries the scripts inside the app and runs them from
  `~/Library/Application Support/Meeting Recorder`. It also picks up your login shell's environment,
  so `PATH`, `AWS_PROFILE` and `TOPICS_*` work as they do in a terminal. `--demo recording` shows
  made-up data, for screenshots.
- `transcript.py` — merges both tracks' transcripts, removes mic lines that are just the meeting
  audio leaking in, strips fillers, fixes vocabulary, inserts bookmarks, applies speaker labels.
- `topics.py` — with `-T`, follows the live subtitle log and asks the model for the current topic
  and key themes (passing its previous answer so the list stays stable), writing `topics.json` for
  the TUI and `topics.txt` for the recording. Runs as a sidecar so a slow model never stalls capture.
- `ask.py` — with `-a`, answers the questions the TUI appends to `ask-q.jsonl`, streaming each
  answer into `ask.json` for the TUI and logging it to `ask.txt`. Shares the Claude client in `topics.py`.
- `diarize.py` — optional speaker diarization with [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)
  (pyannote segmentation + CAM++ speaker embeddings trained on VoxCeleb), run in its own venv.
  The clustering threshold is tuned per voice model: on excerpts of real earnings calls the
  library's default split one voice into several speakers, and the tuned value brought the share
  of speech given to the wrong speaker from 37% to 8%. Passing the number of speakers (`-s N`)
  is still the most reliable. Installs from before 0.3 download the new voice model (30 MB) the
  first time speakers are separated, and fall back to the old one when offline.

## Notes

- Recording people may require their consent where you live — tell participants.
- Output selection changes the macOS default output; apps set to a specific speaker won't follow,
  but all system audio is captured regardless of the output device.
- Everything runs locally; nothing is uploaded — except with `-T` on the `bedrock` (default) or
  `anthropic` engines, which send the live subtitle text (not audio) to Claude on Amazon Bedrock in
  your AWS account or to the Claude API.
  Use `TOPICS_ENGINE=local` to keep that on the Mac too.
