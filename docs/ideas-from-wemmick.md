# Ideas from Wemmick

[Wemmick](https://github.com/JonathanGarro/wemmick) (MIT licence) is another private, on-device
meeting recorder for the Mac. It's built around a different flow: you drop in a recording or record
a call, it's transcribed afterwards, speakers are named from voice profiles, and a note is written
and sent to Obsidian or a to-do app. These are the parts worth bringing here, most useful first.
Code taken from it should credit it.

## Worth doing

### 1. Offer to record when a call starts (done, see below)

Wemmick checks every 2 seconds which apps are using the microphone, through Core Audio's process
list (`kAudioHardwarePropertyProcessObjectList`, then `kAudioProcessPropertyIsRunningInput` and
`kAudioProcessPropertyBundleID` for each). When Zoom, Teams, Webex, Slack, FaceTime or a browser
starts using the mic, it posts a notification with a **Record** button. When that app stops, it
offers **Stop recording**. Nothing is recorded to do this.

This matters most for people who aren't comfortable with the app: forgetting to press record is
the most common way to lose a meeting. Source: `mac/Sources/Wemmick/CallDetector.swift`.

**Here:** `CallWatcher` in `gui.swift`. It also shows a "Zoom is using the microphone" tile on
the New recording screen, can be switched off in Settings, and Settings has **Open at login** so
the app is there to notice calls.

### 2. Record the meeting audio with a Core Audio process tap

We capture system audio with ScreenCaptureKit, which is why macOS asks for *Screen & System Audio
Recording*. Wemmick uses a Core Audio process tap plus a private aggregate device with the mic,
which asks only for *System Audio Recording*. It's a less alarming prompt, and doesn't come with
the "quit and reopen" step.

It may also remove the cause of the 17 Dec cut-offs: ScreenCaptureKit kept delivering silence
while the meeting was playing. The watchdog already confirms that against a process tap
(`SystemAudioProbe` in `capture.swift`), so most of the code exists. This is the riskiest item:
it changes the core of recording and needs testing with real calls, output-device changes and
Bluetooth headsets. Wemmick's README describes how it handles those (following the output once
headphones settle, restarting a side that delivers nothing, with backoff).

### 3. Ship the tools inside the app, so Homebrew isn't needed

Wemmick bundles uv and an LGPL build of ffmpeg (`scripts/build_ffmpeg.py`: a pinned release,
checked against its checksum, configured with nothing GPL or nonfree, with the licence in the app).
uv downloads Python and the packages on first launch, with progress on screen. Users only drag
the app to Applications.

For us this removes the hardest step in [INSTALL.md](INSTALL.md): pasting the Homebrew command into
Terminal. We'd also need to ship, prebuilt: whisper.cpp's `libparakeet` and the VAD tool, the
Parakeet worker and the capture helper (today compiled on the user's Mac, which needs the Xcode
command line tools). That's more than Wemmick ships, but it's what makes the app really easy to
install.

### 4. Notarize, and add updates

A release signed with a Developer ID certificate and notarized opens with only the usual
"downloaded from the internet" question, with no **Open Anyway** step and no permissions to
grant again after each update. It needs an Apple Developer account ($99 a year). Wemmick's
`make_app.py --release` shows the sequence: hardened runtime, notarize and staple the app, then the
DMG. Once notarized, Sparkle can check the latest GitHub release once a day and install updates on
quit (`mac/Sources/Wemmick/Updates.swift`).

## Maybe later

5. **A meeting note when you stop.** Claude writes a note from the transcript in a template:
   summary, decisions and next steps, or one-on-one. Templates are Markdown files with placeholders,
   and the heading, date and attendees are filled in by code, never by the model. We already track
   topics and decisions live, so this is a natural, small step.
6. **Named speakers** instead of Them 1 / Them 2. Voices are matched against enrolled profiles by
   cosine similarity (named at 0.6 or above, otherwise asked), and confirming a name adds that
   voice to the profile. We already have the speaker-embedding model the live labels use. What's
   missing is storing profiles and a screen for naming speakers.
7. **Transcribe an existing recording** dropped on the window, from a phone or a dictaphone.
   Done in 0.2: **Import a file…** in the app, `record-meeting --import` in the terminal.

## Not taking

- The Obsidian, Things, Todoist, Reminders and Plaud integrations, and the People and Data pages:
  specific to Wemmick's workflow.
- Its transcription stack (mlx-whisper plus pyannote). Parakeet is faster here, and pyannote needs
  a Hugging Face token, which is more setup for non-technical users.
- Audio echo removal (`local_transcription/echo.py`, an adaptive filter that takes the speakers'
  sound out of the mic). It's clever, but `transcript.py` already drops mic lines that are just the
  meeting leaking in. Worth another look if people on laptop speakers get doubled lines.
