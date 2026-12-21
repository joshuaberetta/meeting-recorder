# Installing Meeting Recorder

This takes about 10 minutes, and you only do it once. You need:

- a Mac with **macOS 15 (Sequoia) or later**. To check, open the Apple menu  and choose About This Mac.
- your Mac password (the one you log in with);
- an internet connection. The first recording downloads the speech-recognition model, several hundred MB.

## 1. Download and install the app

1. Go to the [latest release](https://github.com/joshuaberetta/meeting-recorder/releases/latest)
   and click **MeetingRecorder-….dmg** under *Assets* to download it.
2. Open the downloaded file. A window appears with **Meeting Recorder** and an **Applications** folder.
3. Drag **Meeting Recorder** onto **Applications**.
4. Close the window. You can drag the "Meeting Recorder" disk on your desktop or in Finder to the Bin to eject it.

## 2. Open it the first time

Meeting Recorder isn't from the App Store, so macOS asks you to confirm the first time you open it.

1. Open **Applications** in Finder and double-click **Meeting Recorder**.
2. macOS says *"Meeting Recorder" Not Opened* (or *can't be opened because Apple cannot check it*).
   Click **Done** (or **OK**).
3. Open **System Settings** → **Privacy & Security**. Scroll down to the message saying
   *"Meeting Recorder" was blocked* and click **Open Anyway**. Enter your password.
4. Click **Open Anyway** once more. From now on it opens normally, from Launchpad or Spotlight
   (⌘ Space, type "Meeting Recorder").

## 3. One-time setup inside the app

Meeting Recorder uses a few free tools to record and transcribe. If any are missing, the app shows
a **One-time setup** box at the top of the window.

**If the box has an "Install them" button**, click it and wait a few minutes until it says it's
done. Then click **Check again**. That's it.

**If it asks you to install Homebrew first** (most Macs), do this once:

1. Click **Copy** next to the line starting with `/bin/bash`, then click **Open Terminal**.
2. In the Terminal window, paste (⌘V) and press **Return**.
3. Type your Mac password when asked and press **Return**. Nothing shows while you type; that's normal.
4. Press **Return** again when it asks you to. If macOS offers to install the *command line
   developer tools*, click **Install** and wait for it to finish.
5. It takes a few minutes. When you see **Installation successful**, close Terminal.
6. Back in Meeting Recorder, click **Check again**, then **Install them**.

## 4. Your first recording

1. Choose **Online call**, **In person** or **Notes**, give it a name if you like, and click
   **Start recording**.
2. macOS asks for permission the first time. Click **Allow** for each:
   - **Microphone**, to record what you say;
   - **Screen & System Audio Recording**, to record what you hear from the call. Meeting Recorder
     doesn't record your screen, only the sound.

   If it says it needs to restart the app, let it, or quit Meeting Recorder (⌘Q) and open it again.
3. If you use Zoom, Teams or Google Meet, macOS may also ask about **Accessibility**. This lets
   Meeting Recorder see when you mute yourself in the call, and mute your track too. It's optional.
4. The very first recording takes a minute or two longer to start, while the speech model downloads.

Meeting Recorder can also notice when a call starts (Zoom, Teams, Meet in a browser and others)
and offer to record it. macOS asks whether it may show **notifications**: click **Allow**. Then a
notification with a **Record** button appears when a call app starts using the microphone, and
one with **Stop and save** when the call ends. It only works while Meeting Recorder is open, so
switch on **Open at login** in Settings if you'd like it always ready. Closing the window keeps
it running.

While recording you'll see two level meters: **Meeting audio** (what you hear) and **Your mic**.
Check they both move when people talk. Click **Stop and save** (or press ⌘.) when you're done.
Saving takes a minute or two. Your recordings are listed on the left, and the files are in the
**Recordings** folder in your home folder.

Tell the people in the meeting that you're recording. In many places you have to.

## Topics and Ask Claude (optional)

The **Topics and decisions** and **Ask Claude** features use Claude, Anthropic's AI. They need a
Claude API key. Anthropic charges per use, so longer meetings cost more. You can set a monthly
spending limit in the Anthropic console.

1. Create a key at [console.anthropic.com](https://console.anthropic.com/settings/keys).
2. In Meeting Recorder, open **Settings** (⌘,), paste the key into **Claude API key** and click **Save**.

Only the text of the subtitles is sent to Claude, never the audio. If you'd rather not use Claude,
switch these two off when you start a recording. Everything else works without it.

## If something goes wrong

- **The Meeting audio meter doesn't move.** Check the call is playing on this Mac (you can hear it).
  Click the **⋯** button in the audio box and choose **Restart audio capture**.
- **"Needs permission" after starting.** Open **System Settings** → **Privacy & Security** →
  **Screen & System Audio Recording**, and **Microphone**. Switch Meeting Recorder on in both, then
  quit and reopen the app.
- **The app quit or the Mac restarted during a recording.** The audio is kept. The sidebar shows
  *interrupted recording*. Click **Recover**.
- **Names or jargon spelled wrong in transcripts.** Settings → **Edit spelling fixes**: one word
  per line, for example `Kobo`, or `Kobo: cobo, coba` to list the mistakes to correct.

## Updating

Download the new release and drag it to Applications again, replacing the old one. macOS asks
you to confirm with **Open Anyway** again (step 2), and may ask for permissions again too.

## Uninstalling

Drag **Meeting Recorder** from Applications to the Bin. To remove everything else as well, delete
`~/Library/Application Support/Meeting Recorder`, and `~/.local/share/whisper-models`, which holds the
speech models. Your recordings stay in `~/Recordings` until you delete them.
